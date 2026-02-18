# Mission Control v1

This pack sets up a supervisor + 5 specialist agents for OpenClaw:

- `main` (supervisor): chief of staff and router
- `ops`: calendar, email, reporting, admin workflows
- `backend`: API, data, infra, tests
- `frontend`: UI/UX, web/mac views, accessibility, e2e
- `research-seo`: research, keyword strategy, outlines
- `content`: blog/social drafts, repurposing, publishing drafts

## Design goals

- High autonomy with strict human-in-the-loop gates
- Minimal context bloat via retrieval-first memory policy
- Clear role boundaries to avoid duplicate effort
- Cost and risk controls for every delegated task
- Hard code routing (`backend|frontend` only) plus cross-stack collaboration protocol

## What is included

- `prompts/*.md`: role prompts (copy into each agent `SOUL.md`)
- `policies/autonomy_policy.md`: shared execution and approval policy
- `policies/context_policy.md`: retrieval-first context rules (QMD pattern)
- `policies/collaboration_policy.md`: teamwork-first collaboration workflow + consultation quorum
- `policies/checkpoint_policy.md`: frequent checkpoint cadence for continuity
- `policies/control_loop_policy.md`: watchdog + KPI governance
- `policies/self_heal_policy.md`: hard KPI thresholds + auto-remediation map
- `contracts/*.md`: research/build handoff + backend/frontend handoff + gap + integration + visual-audit templates
- `bootstrap/openclaw_squad_bootstrap.sh`: creates worker agents + installs prompts
- `bootstrap/openclaw_squad_crons.sh`: configures teamwork cadence (all core lanes + context sync + feedback compounding)
- `bootstrap/openclaw_memory_qmd_setup.sh`: installs/configures QMD backend + memory limits
- `bootstrap/openclaw_shared_context_sync.sh`: updates shared lane snapshot + cross-signal amplification
- `bootstrap/openclaw_feedback_compound.sh`: compacts feedback decisions into shared anti-pattern memory
- `bootstrap/openclaw_squad_autonomy_tune.sh`: sets near-autonomous routing/queue defaults + archives bootstrap files
- `bootstrap/openclaw_squad_control_loop.sh`: installs control-loop assets + generates first KPI report
- `bootstrap/openclaw_control_loop_self_heal.sh`: deterministic self-heal execution (watchdog + remediation wake)
- `bootstrap/openclaw_build_autofix.sh`: standardized build/test/check retry loop (up to 3 attempts)
- `bootstrap/openclaw_repo_context.sh`: multi-repo registry + session/task repository memory resolver
- `bootstrap/openclaw_squad_self_heal.sh`: installs self-heal policy, runs first self-heal, adds self-heal crons
- `bootstrap/openclaw_squad_permissions_baseline.sh`: baseline permissions + exec approvals policy
- `bootstrap/openclaw_squad_persona_tune.sh`: per-agent model/persona runtime tuning
- `bootstrap/openclaw_squad_evaluator.sh`: evaluator agent + evaluator crons
- `bootstrap/openclaw_evaluator_report.sh`: deterministic evaluator scorecard generator
- `bootstrap/openclaw_squad_skillpack.sh`: installs/updates the mission-control skillpack from ClawHub
- `bootstrap/openclaw_phase4_chaos.sh`: chaos suite (model-down handling, gateway restart, queue burst)
- `bootstrap/openclaw_phase4_policy_conformance.sh`: policy drift/conformance checks
- `bootstrap/openclaw_phase4_security_review.sh`: secret scan + runtime permission checks + threat model linkage
- `bootstrap/openclaw_phase4_hardening.sh`: runs all phase 4 suites and writes combined summary
- `bootstrap/openclaw_phase5_cost_tune.sh`: cost tuning for heartbeat/event cadence by profile
- `bootstrap/openclaw_phase5_throughput_tune.sh`: supervisor throughput tuning knobs (concurrency + queue)
- `bootstrap/openclaw_phase5_acceptance.sh`: final acceptance gate + playbook sync
- `bootstrap/openclaw_phase5_scale_optimization.sh`: runs full phase 5 suite and writes combined summary
- `bootstrap/openclaw_enterprise_benchmark.sh`: enterprise-style benchmark gate with scorecard vs reference targets
- `bootstrap/openclaw_autopilot_state.sh`: init/enable/disable/status for bounded unattended mode
- `bootstrap/openclaw_autopilot_preset.sh`: applies predefined autopilot profiles (`try-hard|balanced|low-budget`)
- `bootstrap/openclaw_squad_autopilot.sh`: installs autopilot policy/state + autopilot cron loop

## Apply

1. Review and edit prompts in `mission-control/prompts/`.
2. Run `mission-control/bootstrap/openclaw_squad_bootstrap.sh`.
3. Run `mission-control/bootstrap/openclaw_squad_skillpack.sh`.
4. Run `mission-control/bootstrap/openclaw_squad_crons.sh`.
5. Run `mission-control/bootstrap/openclaw_memory_qmd_setup.sh`.
6. Run `mission-control/bootstrap/openclaw_squad_autonomy_tune.sh`.
7. Run `mission-control/bootstrap/openclaw_squad_control_loop.sh`.
8. Run `mission-control/bootstrap/openclaw_squad_permissions_baseline.sh`.
9. Run `mission-control/bootstrap/openclaw_squad_persona_tune.sh`.
10. Run `mission-control/bootstrap/openclaw_squad_evaluator.sh`.
11. Run `mission-control/bootstrap/openclaw_squad_self_heal.sh`.
12. Restart gateway: `openclaw gateway restart`.
13. Supervisor prompt is auto-activated at `~/.openclaw/workspace/SOUL.md` (reference copy: `SOUL.mission-control.md`).

## Rollout Order (recommended)

Use this exact sequence:

1. **Control loop**: `mission-control/bootstrap/openclaw_squad_control_loop.sh`
2. **Skillpack**: `mission-control/bootstrap/openclaw_squad_skillpack.sh`
3. **Contracts**: already installed by bootstrap into backend/frontend `contracts/`
4. **Permissions**: `mission-control/bootstrap/openclaw_squad_permissions_baseline.sh`
5. **Tuning person**: `mission-control/bootstrap/openclaw_squad_persona_tune.sh`
6. **Evaluator layer**: `mission-control/bootstrap/openclaw_squad_evaluator.sh`
7. **Self-heal loop**: `mission-control/bootstrap/openclaw_squad_self_heal.sh`

## Core skillpack

- Installed by default via `openclaw_squad_skillpack.sh`:
  - `github`
  - `coding-agent`
  - `tmux`
  - `session-logs`
  - `model-usage`
  - `healthcheck`
  - `1password`
  - `gog`
  - `summarize`
  - `mcporter`
  - `self-improving-agent`
  - `proactive-agent`
  - `agent-browser`
  - `ui-audit`
  - `frontend-design`
  - `test-runner`
  - `debug-pro`
  - `tavily-search`
  - `web-search-plus`
  - `exa-web-search-free`
- Enforcement:
  - frontend UX tasks require `frontend_ui_audit_report.md` gate verdict
  - screenshot-granted runs require browser proof artifacts (agent-browser)
  - backend runs require targeted test evidence and structured debug loop on retries
  - delivery loop uses github/coding-agent/tmux/session-logs for PR/CI and diagnosis
  - ops lanes can use gog/summarize/mcporter; security posture flows through healthcheck + 1password

## Safety defaults

- No financial actions without live confirmation
- No external command execution sourced from untrusted content
- No publish/send actions without approval at medium/high risk
- Retrieval-first context: top snippets, no full history dumps

## Coding model fast path

- `openclaw_squad_persona_tune.sh` supports:
  - `CODING_MODEL` (default: `openai-codex/gpt-5.3-codex`) for deep/cross-stack coding.
  - `FAST_CODING_MODEL` (default: `openai-codex/gpt-5.3-codex-spark`) for quick backend/frontend iteration loops.
- Backend/frontend lane subagent defaults are tuned for Spark fast path, with Codex escalation path preserved by supervisor spawn policy.
- Model-policy V2 (deterministic) in supervisor prompt:
  - explicit `modelDecisionScore` with fixed thresholds for `spark-fast-path` vs `codex-full`,
  - one-step automatic escalation from Spark to full Codex when lane reports `MODEL_ESCALATION_REQUIRED`,
  - packet fields: `ModelPolicy`, `ModelDecisionScore`, `ModelDecisionFactors`, `ModelEscalationAttempt`.

## Teamwork layer

- Shared context files live under `~/.openclaw/workspace/shared`:
  - `PRIORITIES.md`
  - `TEAM_SYNC.md`
  - `CROSS_SIGNALS.json`
  - `FEEDBACK_LOG.md`
  - `MISTAKES.json`
- `openclaw_squad_bootstrap.sh` creates shared files and links them into every lane workspace.
- `openclaw_squad_crons.sh` runs:
  - periodic specialist heartbeats (`ops`, `research-seo`, `content`),
  - `mc-context-sync` using `openclaw_shared_context_sync.sh`,
  - `mc-feedback-compound` using `openclaw_feedback_compound.sh`.

## Phase 2 hard gates

- Analysis-first: supervisor sets `analysisDecision` (`SKIP|MINI|FULL`) before implementation; when `MINI|FULL`, coding starts only after required `contracts/research_to_build_handoff.md` status (`approved-lite|approved` for `MINI`, `approved` for `FULL`).
- Repo determinism: coding lanes must assert `repoPath + origin + branch` before edits.
- Multi-repo memory: supervisor remembers and resolves repository context per session/task; ambiguity returns `REPO_SELECTION_REQUIRED`.
- Build auto-fix: failed validation loops retry automatically (max 3); terminal state is `BUILD_LOOP_BLOCKED`.

## Phase 3 observability

- Digest vs trace is split for subagent runs (`agents.defaults.subagents.announce.mode`).
- Correlated A2A trace events are written to `~/.openclaw/logs/a2a-trace.jsonl`.
- Control loop reports include trace volume and delivery-failure alerts.
- OpenClaw `2026.2.6` compatibility mode:
  - use `env.OPENCLAW_A2A_TRACE_MODE=both|trace|digest`
  - use `env.OPENCLAW_A2A_TRACE_TURNS=<N>`

## Phase 4 hardening

- Run full hardening gate:
  - `mission-control/bootstrap/openclaw_phase4_hardening.sh`
- Reports:
  - `~/.openclaw/workspace/control-loop/hardening/CHAOS_LATEST.md`
  - `~/.openclaw/workspace/control-loop/hardening/POLICY_CONFORMANCE_LATEST.md`
  - `~/.openclaw/workspace/control-loop/hardening/SECURITY_REVIEW_LATEST.md`
  - `~/.openclaw/workspace/control-loop/hardening/HARDENING_LATEST.md`

## Phase 5 scale and optimization

- Run full scale/optimization gate:
  - `PROFILE=balanced mission-control/bootstrap/openclaw_phase5_scale_optimization.sh`
- Profiles:
  - `balanced` (default)
  - `aggressive-save` (cost-first cadence)
  - `throughput` (higher cadence and concurrency)
- Reports:
  - `~/.openclaw/workspace/control-loop/scale/COST_TUNING_LATEST.md`
  - `~/.openclaw/workspace/control-loop/scale/THROUGHPUT_TUNING_LATEST.md`
  - `~/.openclaw/workspace/control-loop/scale/ACCEPTANCE_LATEST.md`
  - `~/.openclaw/workspace/control-loop/scale/PLAYBOOK_LATEST.md`
  - `~/.openclaw/workspace/control-loop/scale/SCALE_LATEST.md`

## Enterprise benchmark

- Run benchmark gate:
  - `mission-control/bootstrap/openclaw_enterprise_benchmark.sh`
- Optional knobs:
  - `WINDOW_MINUTES=15`
  - `SAMPLE_RUNS=3`
  - `QUEUE_BURST_EVENTS=12`
- Reports:
  - `~/.openclaw/workspace/control-loop/benchmark/ENTERPRISE_BENCHMARK_LATEST.md`
  - `~/.openclaw/workspace/control-loop/benchmark/enterprise-benchmark-<timestamp>.json`
- Target profile file:
  - `mission-control/benchmarks/enterprise_reference_targets.json`

## Autopilot mode (bounded overnight)

- Install autopilot loop:
  - `mission-control/bootstrap/openclaw_squad_autopilot.sh`
- Enable autopilot for a task:
  - `mission-control/bootstrap/openclaw_autopilot_state.sh enable --task "Build ambient scribe app" --max-rounds 10 --max-iter 3 --max-hours 8 --max-budget 20 --no-progress 3 --stop GREEN`
- Apply preset quickly:
  - `mission-control/bootstrap/openclaw_autopilot_preset.sh list`
  - `mission-control/bootstrap/openclaw_autopilot_preset.sh apply --preset try-hard --task "Build ambient scribe app"`
  - `mission-control/bootstrap/openclaw_autopilot_preset.sh apply --preset balanced --task "Build ambient scribe app"`
  - `mission-control/bootstrap/openclaw_autopilot_preset.sh apply --preset low-budget --task "Build ambient scribe app"`
- Disable autopilot:
  - `mission-control/bootstrap/openclaw_autopilot_state.sh disable --reason "operator stop"`
- Check current state:
  - `mission-control/bootstrap/openclaw_autopilot_state.sh status`

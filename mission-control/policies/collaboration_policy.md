# Collaboration Policy v2 (Teamwork-First Delivery)

## Goal
Keep all lanes aligned, avoid duplicated work, and increase multi-agent throughput by design.

## Roles
- Supervisor: plans, routes, resolves conflicts, and enforces consultation.
- Backend: owns API/data/infra implementation and contract publication.
- Frontend: owns client/UI implementation and contract validation.
- Ops: owns operating cadence, context sync, and watchdog hygiene.
- Research-seo: owns evidence and directional hypotheses.
- Content: owns narrative execution.
- Evaluator: owns quality gate and acceptance discipline.

## Shared context layer (required)
- `shared/PRIORITIES.md`: current ranked priorities and constraints.
- `shared/TEAM_SYNC.md`: latest cross-lane state snapshot.
- `shared/CROSS_SIGNALS.json`: convergent signals seen by 2+ lanes.
- `shared/FEEDBACK_LOG.md`: operator decisions (`approve|reject|edit`) and rationale.
- `shared/MISTAKES.json`: distilled anti-patterns and "do not repeat" rules.

Every lane must read `shared/PRIORITIES.md` and `shared/MISTAKES.json` before non-trivial execution.
Supervisor and ops must keep `shared/TEAM_SYNC.md` and `shared/CROSS_SIGNALS.json` fresh on schedule.

## Required workflow for cross-stack tasks
1) Analysis-first gate for implementation work:
   - Supervisor sets `analysisDecision` (`SKIP|MINI|FULL`) before coding starts.
   - If `analysisDecision=MINI|FULL`, `research-seo` publishes `contracts/research_to_build_handoff.md`.
   - Required brief status:
     - `FULL` -> `approved`
     - `MINI` -> `approved-lite|approved`
   - Without required brief status, task state is `RESEARCH_GATE_BLOCKED`.
2) Supervisor splits work into linked backend + frontend subtasks.
3) Backend publishes a handoff contract:
   - interface/schema
   - error states
   - edge cases
   - examples
   - use `contracts/backend_to_frontend_contract.md`
4) Frontend either:
   - accepts contract and proceeds, or
   - returns a contract-gap report using `contracts/frontend_contract_gap_report.md`.
5) Backend/frontend implement in separate ownership lanes.
6) Integration checkpoint validates end-to-end behavior before closure using `contracts/integration_checkpoint.md`.

## Required consultation workflow (all non-trivial tasks)
1) Supervisor performs a consultation round before final routing:
   - minimum 2 consulted lanes for single-domain work,
   - minimum 3 consulted lanes for cross-domain work.
2) Consultation output must include:
   - lane recommendation,
   - risks,
   - exact next step.
3) Supervisor writes the synthesized decision to `shared/TEAM_SYNC.md` before execution.
4) If consulted lanes materially disagree:
   - record dissent in `shared/TEAM_SYNC.md`,
   - route to evaluator for tie-break before closure.

## Cross-signal detection
- Signals come from explicit `Signal:` lines in lane artifacts (`WORKING.md`, `DECISIONS.md`).
- Any signal present in 2+ lanes is marked `amplified` in `shared/CROSS_SIGNALS.json`.
- Amplified signals must be considered in routing priority.

## Conflict prevention
- One active owner per file.
- Shared files are limited to contract artifacts and agreed shared types.
- No silent contract changes.
- No speculative parallel rewrites of the same behavior.
- No isolated high-impact plans without consultation evidence.

## Escalation
Escalate to supervisor when:
- contract ambiguity blocks progress
- both lanes need the same file
- integration fails due to drift
- cross-signal indicates conflicting strategy between lanes

## State codes (required)
Every cross-stack task ends with one of:
- `DONE`
- `BLOCKED`
- `RETRYING`
- `ESCALATE`

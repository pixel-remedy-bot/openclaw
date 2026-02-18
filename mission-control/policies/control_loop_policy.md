# Control Loop Policy v1

## Goal
Keep the squad self-correcting: detect drift early, recover automatically, escalate only when needed.

## Ownership
- `ops` owns control-loop checks and reporting cadence.
- `main` owns escalation decisions and rerouting.
- `backend|frontend|research-seo|content` must emit machine-readable task states.

## KPI Set (minimum)
- `delegation_success_rate`: successful routed subagent runs / all delegated runs (target >= 95%).
- `autonomy_close_rate`: tasks closed without human intervention / all tasks (target >= 80%).
- `stalled_task_count`: active tasks with no checkpoint update over threshold (target = 0).
- `approval_block_rate`: runs blocked by approvals / all runs requiring exec (target <= 15%).
- `retry_rate`: tasks retried due to non-terminal failures / all tasks (target <= 20%).
- `mode_declared_rate`: delegated runs with explicit mode (`VERIFICATION_ONLY|TRIVIAL_UI_HOTFIX|NON_TRIVIAL_BUILD`) / delegated runs (target >= 95%).
- `research_gate_blocked_count`: coding starts blocked due to missing/invalid research handoff (target = 0 for active implementation).
- `repo_determinism_failures`: repo context/origin/branch assertion failures (target = 0).
- `repo_selection_required_count`: ambiguous multi-repo context requiring user selection (target -> trending down).
- `build_loop_blocked_count`: runs that exhausted 3 fix loops without recovery (target = 0).
- `a2a_trace_events_window`: A2A trace events emitted in KPI window (target > 0 when delegated runs > 0).
- `a2a_trace_delivery_failures_window`: failed trace deliveries (target = 0).
- `frontend_screenshot_required_window`: whether screenshot proof is enabled for active frontend window (1=yes, 0=no).
- `brand_fidelity_breaches_window`: UX-visible tasks missing design-system continuity evidence (target = 0).
- `visual_audit_breaches_window`: UX-visible tasks missing browser capture/pixel-diff/self-critique evidence (target = 0).
- `ui_audit_breaches_window`: UX-visible tasks missing or failing `contracts/frontend_ui_audit_report.md` (target = 0).
- `verification_local_evidence_compliance_rate`: verification-only runs with explicit local evidence context (target >= 95%).
- `verification_acceptance_coverage_rate`: verification-only runs carrying explicit acceptance criteria (target >= 95%).
- `verification_evidence_ref_coverage_rate`: verification-only runs carrying evidence refs (target >= 95%).

## Cadence
- Watchdog: every 5 minutes.
- KPI report: every 15 minutes.
- Daily summary: once per day with trend notes and top 3 bottlenecks.

## Watchdog Rules
1) If task has no checkpoint update for `stallMinutes`:
   - mark `STALLED`,
   - trigger one automatic retry in the same lane,
   - if retry also stalls, escalate to `main` as `ESCALATE`.
2) If routing mismatch is detected (`childSessionKey` lane mismatch):
   - retry once with explicit `agentId`,
   - on second failure emit `ROUTING_BLOCKED`.
3) If approval-block repeats for the same lane:
   - emit `APPROVAL_HOTSPOT`,
   - recommend allowlist/policy patch.
4) If `RESEARCH_GATE_BLOCKED` is emitted:
   - route task to `research-seo`,
   - require `contracts/research_to_build_handoff.md` status based on `analysisDecision` before re-entering build lanes:
     - `FULL` -> `approved`
     - `MINI` -> `approved-lite|approved`
5) If `CONSULTATION_BLOCKED` is emitted:
   - stop execution in implementation lanes,
   - require supervisor consultation evidence (`consultedLanes` + recommendations + dissent) in `shared/TEAM_SYNC.md`,
   - only then retry routing.
6) If `REPO_CONTEXT_BLOCKED|REPO_ORIGIN_MISMATCH|REPO_BRANCH_DRIFT` is emitted:
   - stop implementation,
   - restore deterministic repo context via `openclaw_repo_context.sh resolve/remember`,
   - reroute same lane with explicit `repoPath/repoUrl/baseBranch/workBranch`,
   - only then retry worker run.
7) If `BUILD_LOOP_BLOCKED` is emitted:
   - escalate to `main`,
   - enforce root-cause note + minimal reproducible command before next retry.
8) If A2A trace delivery failures are detected:
   - verify trace target routing (channel/to/accountId),
   - keep digest mode active for user continuity,
   - escalate as `OBSERVABILITY_GAP` if failures persist across 2 windows.
9) If `PUSH_APPROVAL_REQUIRED` is emitted:
   - stop deployment/push step,
   - request operator approval token,
   - retry push only after fresh token evidence is present.
10) If `VISUAL_AUDIT_BLOCKED` is emitted:
   - stop further UI merge-ready decisions,
   - require fresh `contracts/frontend_visual_audit_checkpoint.md` with explicit screenshot decision (`granted|declined`),
   - require fresh `contracts/frontend_ui_audit_report.md` with verdict `pass`,
   - if decision is `granted`, require all gate lines set to `pass`,
   - rerun evaluator before resuming autonomous UI edits.
11) For every frontend UI task:
   - require explicit screenshot decision (`granted|declined`) before implementation,
   - if `granted`, enforce 5-minute proof SLA and section-by-section capture (`fullPage=false`),
   - if `declined`, skip screenshot SLA checks for that run.
12) If verification-only quality signals regress (`mode_declared_rate < 95%` or any verification coverage KPI < 95%):
   - block autonomous closure for verification tasks,
   - require supervisor to include explicit mode + acceptance criteria + evidence refs on next retry,
   - rerun evaluator before allowing `DONE`.

## Mandatory Output Format (control-loop reports)
- Timestamp
- KPI snapshot
- Incidents (if any)
- Actions taken automatically
- Open escalations
- Next exact action

## Self-Heal Hook
- After each KPI report, run `bootstrap/openclaw_control_loop_self_heal.sh`.
- Source of truth for thresholds/actions: `SELF_HEAL_POLICY.md`.

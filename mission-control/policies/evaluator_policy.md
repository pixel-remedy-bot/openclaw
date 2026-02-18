# Evaluator Policy v1

## Goal
Create a hard quality gate above autonomous execution.

## Score Thresholds
- `quality >= 75`
- `brandFidelity >= 90` for UX-visible work
- `risk >= 80`
- `contract >= 80`
- `cost >= 70`
- `global >= 75`

## Decision Mapping
- If `global >= 85` and no critical incident: `DONE`
- If `75 <= global < 85`: `RETRYING`
- If `60 <= global < 75`: `BLOCKED`
- If `global < 60`: `ESCALATE`
- If evidence is missing for critical dimensions: `BLOCKED`
- If brand fidelity check fails/missing for UX-visible work: `QUALITY_GATE_BLOCKED`
- If visual audit check fails/missing for UX-visible work: `QUALITY_GATE_BLOCKED`
- If `contracts/frontend_ui_audit_report.md` is missing or verdict is `fail` for UX-visible work: `VISUAL_AUDIT_BLOCKED`
- For frontend screenshot proof, require explicit decision (`granted|declined`); if `granted`, screenshot audit evidence is mandatory.

## Evidence Requirements
- Must reference concrete signals from `control-loop/LATEST.md`
- Must reference contract artifacts for cross-stack work
- UX-visible work must include `contracts/frontend_ui_audit_report.md`
- Must include at least one corrective action when decision != `DONE`

## Escalation Rules
- Two consecutive `RETRYING` for same objective -> `ESCALATE`
- Any security/compliance concern -> `ESCALATE`
- Routing instability (`ROUTING_BLOCKED`) persisting over two windows -> `ESCALATE`

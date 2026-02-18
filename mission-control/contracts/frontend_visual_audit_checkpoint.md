# Frontend Visual Audit Checkpoint (Template)

## Context
- `CONTRACT_ID`: YYYYMMDD-HHMM-<slug>
- `Owner`: frontend
- `Status`: draft | approved | failed
- `Stage`: A-proposal | B-implementation
- `Screenshot capture decision`: pending
- `Screenshot capture options`: granted | declined | pending
- `Screenshot decision evidence` (who/when):
- `Repo path`:
- `Branch`:

## Coverage Matrix
- Routes/screens under audit:
- Desktop viewport:
- Mobile viewport:
- Baseline artifact directory:
- Current artifact directory:

## Capture Commands
- Browser capture command(s):
- Pixel diff command(s):
- Command errors (if any):
- Full-page capture used for proof: no (required when screenshot capture decision = granted)

## Proof Artifacts
- Baseline section screenshots (desktop/mobile + hashes, numbered `1/N ... N/N`):
- Current section screenshots (desktop/mobile + hashes, numbered `1/N ... N/N`):
- Pixel diff output files + hashes:

## Section Capture Plan
- Capture mode: viewport sections (`fullPage=false`)
- Scroll direction/order: top -> bottom
- Overlap target between sections: 10-20%
- Section boundaries used (hero/features/pricing/faq/footer or route-specific equivalent):

## Visual Audit Gates
- Browser capture: pass | fail (required when screenshot capture decision = granted)
- Desktop + mobile coverage: pass | fail (required when screenshot capture decision = granted)
- Pixel diff threshold: pass | fail (required when screenshot capture decision = granted)
- Critical UX issues resolved: pass | fail (required when screenshot capture decision = granted)
- Accessibility smoke: pass | fail (required when screenshot capture decision = granted)

## Pixel Diff Summary
- Allowed threshold:
- Worst-route delta:
- Mean delta:
- Excluded regions:

## Critical Self-Critique
- Information hierarchy: pass | fail
- Spacing rhythm: pass | fail
- Typography readability: pass | fail
- Contrast and focus visibility: pass | fail
- Empty/loading/error state clarity: pass | fail

## Findings
- Defects fixed in this run:
- Remaining defects:
- Follow-up actions:
- UI audit report link (`frontend_ui_audit_report.md`):

## Decision
- `DONE` | `BLOCKED` | `RETRYING` | `ESCALATE`
- Reason:
- Next exact step:

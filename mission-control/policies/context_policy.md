# Context Policy v1 (Retrieval First)

## Problem to prevent
Full-history prompt replay causes context overflow, high token spend, and instability.

## Rules
- Do not include full chat history by default.
- Use local retrieval (QMD-style) for each task.
- Pull only top relevant snippets (target: 2-3 snippets, 1-2 sentences each).
- Add a short rolling summary instead of raw transcript replay.
- Re-query retrieval when task scope changes.

## Prompt assembly order
1. Active task objective
2. Safety and autonomy policy
3. Minimal retrieved evidence snippets
4. Current constraints and output format
5. Last checkpoint summary

## Budgeting defaults
- Input budget per run: 8k tokens
- Output budget per run: 2k tokens
- If estimated run exceeds budget, split into checkpoints

## Checkpointing
After each major step, store:
- what changed
- what remains
- risks/open questions
- exact next step

Minimum cadence:
- at least every 5 minutes while active
- always before cross-agent handoff

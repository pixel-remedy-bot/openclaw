import { createHash } from "node:crypto";
import { appendFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { homedir } from "node:os";
import { dirname, join } from "node:path";

export type MissionControlDecision =
  | "approve"
  | "reject"
  | "edit"
  | "approved_with_feedback"
  | "send"
  | "next"
  | "skip";

const FEEDBACK_HEADER = [
  "# FEEDBACK LOG",
  "",
  "Use one line per decision:",
  '- [YYYY-MM-DD HH:MM UTC] lane=<lane> decision=<approve|reject|edit|approved_with_feedback|send|next|skip> reason="<short reason>" learning="<what to repeat or avoid>"',
  "",
].join("\n");

function sanitizeInlineText(value: string): string {
  return value.replace(/\s+/g, " ").trim();
}

function sanitizeQuoted(value: string): string {
  return sanitizeInlineText(value).replace(/"/g, "'");
}

function resolveFeedbackFilePath(explicit?: string): string {
  const envPath = process.env.OPENCLAW_MISSION_CONTROL_FEEDBACK_FILE?.trim();
  if (explicit?.trim()) {
    return explicit.trim();
  }
  if (envPath) {
    return envPath;
  }
  return `${homedir()}/.openclaw/workspace/shared/FEEDBACK_LOG.md`;
}

function resolveSharedDirPath(feedbackFile: string): string {
  const envPath = process.env.OPENCLAW_MISSION_CONTROL_SHARED_DIR?.trim();
  if (envPath) {
    return envPath;
  }
  return dirname(feedbackFile);
}

function normalizeLane(lane: string): string {
  const normalized = lane.trim().toLowerCase().replace(/\s+/g, "-");
  return normalized || "main";
}

function formatUtcLabel(now: Date): string {
  const year = now.getUTCFullYear();
  const month = String(now.getUTCMonth() + 1).padStart(2, "0");
  const day = String(now.getUTCDate()).padStart(2, "0");
  const hour = String(now.getUTCHours()).padStart(2, "0");
  const minute = String(now.getUTCMinutes()).padStart(2, "0");
  return `${year}-${month}-${day} ${hour}:${minute} UTC`;
}

function eventIdFromFeedbackLine(line: string): string {
  return createHash("sha256")
    .update(sanitizeInlineText(line).toLowerCase(), "utf8")
    .digest("hex")
    .slice(0, 16);
}

async function appendMissionControlDecisionEvent(params: {
  feedbackFile: string;
  lane: string;
  decision: MissionControlDecision;
  reason: string;
  learning: string;
  decisionTimestamp: string;
  decisionTimestampUtc: string;
  eventId: string;
}): Promise<void> {
  const eventsDir = join(resolveSharedDirPath(params.feedbackFile), "events");
  await mkdir(eventsDir, { recursive: true });
  const payload = {
    schemaVersion: "mission-control.event.v1",
    eventType: "feedback_decision_logged",
    eventId: params.eventId,
    timestampUtc: params.decisionTimestampUtc,
    source: "telegram/mission-control-feedback.ts",
    decisionTimestamp: params.decisionTimestamp,
    decisionTimestampUtc: params.decisionTimestampUtc,
    lane: params.lane,
    decision: params.decision,
    reason: params.reason,
    learning: params.learning,
  };
  await appendFile(join(eventsDir, "decision-events.jsonl"), `${JSON.stringify(payload)}\n`, "utf8");
}

function extractDecision(data: string): MissionControlDecision | null {
  const normalized = sanitizeInlineText(data).toLowerCase();
  if (!normalized || normalized.startsWith("commands_page_") || normalized.startsWith("mdl_")) {
    return null;
  }
  if (/\bapproved_with_feedback\b/.test(normalized)) {
    return "approved_with_feedback";
  }
  if (/^(?:\/|mc:decision:)?approve\b|\bapprove\b|\baccept\b/.test(normalized)) {
    return "approve";
  }
  if (/^(?:\/|mc:decision:)?reject\b|\breject\b|\bdeny\b/.test(normalized)) {
    return "reject";
  }
  if (/^(?:\/|mc:decision:)?edit\b|\bedit\b/.test(normalized)) {
    return "edit";
  }
  if (/^(?:\/|mc:decision:)?send\b|\bsend\b/.test(normalized)) {
    return "send";
  }
  if (/^(?:\/|mc:decision:)?next\b|\bnext\b/.test(normalized)) {
    return "next";
  }
  if (/^(?:\/|mc:decision:)?skip\b|\bskip\b/.test(normalized)) {
    return "skip";
  }
  return null;
}

export function parseMissionControlFeedbackFromCallback(data: string): {
  decision: MissionControlDecision;
  reason: string;
} | null {
  const decision = extractDecision(data);
  if (!decision) {
    return null;
  }
  const reason = sanitizeInlineText(data).slice(0, 200) || decision;
  return { decision, reason };
}

export function parseMissionControlFeedbackFromText(text: string): {
  decision: MissionControlDecision;
  reason: string;
  learning?: string;
} | null {
  const compact = sanitizeInlineText(text);
  if (!compact) {
    return null;
  }
  const normalized = compact.toLowerCase();
  const explicitPrefix = /^(?:\/feedback\b|feedback\b|mc[-_\s]?feedback\b|oc[-_\s]?feedback\b)/.test(
    normalized,
  );
  const rejectSignal =
    /\b(reject|deny|rollback|cofn|odrzuc|do poprawy|zla jakosc|nieprofesjonal|nie trzyma|bad ux|broken ux)\b/.test(
      normalized,
    );
  const editSignal = /\b(edit|fix|improve|refine|popraw|doprecyzuj)\b/.test(normalized);
  const approveSignal = /\b(approve|accept|approved|akcept|zatwierdz)\b/.test(normalized);
  if (!explicitPrefix && !rejectSignal && !editSignal && !approveSignal) {
    return null;
  }

  let decision: MissionControlDecision | null = null;
  if (rejectSignal) {
    decision = "reject";
  } else if (editSignal) {
    decision = "edit";
  } else if (approveSignal) {
    decision = "approve";
  }
  if (!decision) {
    return null;
  }

  const reason = compact.slice(0, 220) || decision;
  const learning = decision === "approve" ? undefined : reason;
  return { decision, reason, learning };
}

async function ensureFeedbackLogFile(path: string): Promise<void> {
  await mkdir(dirname(path), { recursive: true });
  try {
    await readFile(path, "utf8");
  } catch {
    await writeFile(path, FEEDBACK_HEADER, "utf8");
  }
}

export async function appendMissionControlFeedbackEntry(params: {
  lane: string;
  decision: MissionControlDecision;
  reason: string;
  learning?: string;
  now?: Date;
  feedbackFile?: string;
}): Promise<void> {
  const file = resolveFeedbackFilePath(params.feedbackFile);
  await ensureFeedbackLogFile(file);
  const now = params.now ?? new Date();
  const lane = normalizeLane(params.lane);
  const decision = params.decision;
  const reason = sanitizeQuoted(params.reason || decision);
  const learning = sanitizeQuoted(params.learning ?? "");
  const decisionTimestamp = formatUtcLabel(now);
  const line = `- [${decisionTimestamp}] lane=${lane} decision=${decision} reason="${reason}" learning="${learning}"`;
  await appendFile(file, `${line}\n`, "utf8");
  await appendMissionControlDecisionEvent({
    feedbackFile: file,
    lane,
    decision,
    reason,
    learning,
    decisionTimestamp,
    decisionTimestampUtc: now.toISOString(),
    eventId: eventIdFromFeedbackLine(line),
  }).catch(() => undefined);
}

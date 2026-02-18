import fs from "node:fs/promises";
import { homedir } from "node:os";
import path from "node:path";
import type { OpenClawConfig } from "../../config/config.js";
import type { SessionEntry } from "../../config/sessions.js";
import { enqueueSystemEvent } from "../../infra/system-events.js";

const MAX_EVENT_CHARS = 4200;
const MAX_ITEM_CHARS = 220;
const MAX_TRANSCRIPT_LINES = 4000;
const DEFAULT_RECENT_LIMIT = 15;
const DEFAULT_SHARED_LIMIT = 8;

type RehydrationRecord = {
  role: string;
  text: string;
  thinking: string[];
  ts?: number;
};

type RehydrationPacketStats = {
  priorityEventCount: number;
  decisionEventCount: number;
  signalEventCount: number;
  recentUserCount: number;
  recentAssistantCount: number;
  recentSystemCount: number;
  recentThinkingCount: number;
  teamSyncBulletCount: number;
  learningBulletCount: number;
  continuityScore: number;
};

type RehydrationPacketResult = {
  packet: string;
  stats: RehydrationPacketStats;
};

type EventRow = Record<string, unknown> & {
  timestampUtc?: string;
  decisionTimestamp?: string;
};

function isEnabled(cfg?: OpenClawConfig, override?: boolean): boolean {
  if (typeof override === "boolean") {
    return override;
  }
  const env = process.env.OPENCLAW_MISSION_CONTROL_REHYDRATE?.trim().toLowerCase();
  if (env) {
    return ["1", "true", "yes", "on"].includes(env);
  }
  const fromConfig = cfg?.env?.OPENCLAW_MISSION_CONTROL_REHYDRATE;
  if (typeof fromConfig === "string") {
    const normalized = fromConfig.trim().toLowerCase();
    return ["1", "true", "yes", "on"].includes(normalized);
  }
  return false;
}

function sharedDirFromEnv(explicit?: string): string {
  if (explicit?.trim()) {
    return explicit.trim();
  }
  const envPath = process.env.OPENCLAW_MISSION_CONTROL_SHARED_DIR?.trim();
  if (envPath) {
    return envPath;
  }
  return path.join(homedir(), ".openclaw", "workspace", "shared");
}

function trimLine(value: string, max = MAX_ITEM_CHARS): string {
  const cleaned = value.replace(/\s+/g, " ").trim();
  if (!cleaned) {
    return "";
  }
  if (cleaned.length <= max) {
    return cleaned;
  }
  return `${cleaned.slice(0, max - 3)}...`;
}

function parseTimestamp(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value)) {
    return value;
  }
  if (typeof value === "string") {
    const parsed = Date.parse(value);
    if (!Number.isNaN(parsed)) {
      return parsed;
    }
    const legacy = value.match(
      /^(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})(?::(\d{2}))?\s+UTC$/,
    );
    if (legacy) {
      const [, year, month, day, hour, minute, second] = legacy;
      const ts = Date.UTC(
        Number(year),
        Number(month) - 1,
        Number(day),
        Number(hour),
        Number(minute),
        Number(second ?? "0"),
      );
      if (Number.isFinite(ts)) {
        return ts;
      }
    }
  }
  return undefined;
}

function extractTextAndThinking(content: unknown): { text: string; thinking: string[] } {
  if (typeof content === "string") {
    return { text: trimLine(content), thinking: [] };
  }
  if (!Array.isArray(content)) {
    return { text: "", thinking: [] };
  }
  const textParts: string[] = [];
  const thinkingParts: string[] = [];
  for (const item of content) {
    if (!item || typeof item !== "object") {
      continue;
    }
    const rec = item as Record<string, unknown>;
    const type = typeof rec.type === "string" ? rec.type : "";
    if (type === "text" && typeof rec.text === "string") {
      textParts.push(rec.text);
      continue;
    }
    if (type === "thinking" && typeof rec.thinking === "string") {
      thinkingParts.push(rec.thinking);
      continue;
    }
    if (typeof rec.text === "string") {
      textParts.push(rec.text);
    }
  }
  return {
    text: trimLine(textParts.join(" ").trim()),
    thinking: thinkingParts.map((entry) => trimLine(entry)).filter(Boolean),
  };
}

async function readTranscriptRecords(sessionFile?: string): Promise<RehydrationRecord[]> {
  if (!sessionFile?.trim()) {
    return [];
  }
  const raw = await fs.readFile(sessionFile, "utf8").catch(() => "");
  if (!raw.trim()) {
    return [];
  }
  const lines = raw.split(/\r?\n/).filter(Boolean);
  const sliced =
    lines.length > MAX_TRANSCRIPT_LINES ? lines.slice(lines.length - MAX_TRANSCRIPT_LINES) : lines;
  const out: RehydrationRecord[] = [];
  for (const line of sliced) {
    let payload: unknown;
    try {
      payload = JSON.parse(line);
    } catch {
      continue;
    }
    if (!payload || typeof payload !== "object") {
      continue;
    }
    const row = payload as Record<string, unknown>;
    if (row.type !== "message" || !row.message || typeof row.message !== "object") {
      continue;
    }
    const message = row.message as Record<string, unknown>;
    const role = typeof message.role === "string" ? message.role : "";
    if (!role) {
      continue;
    }
    const extracted = extractTextAndThinking(message.content);
    if (!extracted.text && extracted.thinking.length === 0) {
      continue;
    }
    out.push({
      role,
      text: extracted.text,
      thinking: extracted.thinking,
      ts: parseTimestamp(message.timestamp),
    });
  }
  return out;
}

function pickRecent(items: string[], limit: number): string[] {
  if (items.length <= limit) {
    return items;
  }
  return items.slice(items.length - limit);
}

function parseJsonLines(raw: string): EventRow[] {
  const out: EventRow[] = [];
  for (const line of raw.split(/\r?\n/)) {
    const trimmed = line.trim();
    if (!trimmed) {
      continue;
    }
    let payload: unknown;
    try {
      payload = JSON.parse(trimmed);
    } catch {
      continue;
    }
    if (!payload || typeof payload !== "object") {
      continue;
    }
    out.push(payload as EventRow);
  }
  return out;
}

async function readRecentEventLines(params: {
  filePath: string;
  nowMs: number;
  maxItems: number;
  formatter: (row: EventRow) => string | null;
}): Promise<string[]> {
  const raw = await fs.readFile(params.filePath, "utf8").catch(() => "");
  if (!raw.trim()) {
    return [];
  }
  const dayAgo = params.nowMs - 24 * 60 * 60 * 1000;
  const rows = parseJsonLines(raw).filter((row) => {
    const ts = parseTimestamp(row.decisionTimestampUtc ?? row.timestampUtc ?? row.decisionTimestamp);
    return typeof ts === "number" ? ts >= dayAgo : false;
  });
  const lines = rows
    .map((row) => params.formatter(row))
    .filter((line): line is string => Boolean(line))
    .map((line) => trimLine(line))
    .filter(Boolean);
  return pickRecent(lines, params.maxItems);
}

async function readRecentSummaryBullets(filePath: string, limit: number): Promise<string[]> {
  const raw = await fs.readFile(filePath, "utf8").catch(() => "");
  if (!raw.trim()) {
    return [];
  }
  const bullets = raw
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.startsWith("- "))
    .map((line) => trimLine(line.slice(2)))
    .filter(Boolean);
  return pickRecent(bullets, limit);
}

function renderSection(title: string, items: string[]): string[] {
  if (items.length === 0) {
    return [`${title}: none`];
  }
  return [`${title}:`, ...items.map((item) => `- ${item}`)];
}

function compactPacket(lines: string[]): string {
  let raw = lines.join("\n").trim();
  if (raw.length <= MAX_EVENT_CHARS) {
    return raw;
  }
  const compacted: string[] = [];
  let used = 0;
  for (const line of lines) {
    const budget = MAX_EVENT_CHARS - used;
    if (budget <= 0) {
      break;
    }
    const next = line.length <= budget ? line : `${line.slice(0, Math.max(0, budget - 3))}...`;
    compacted.push(next);
    used += next.length + 1;
    if (used >= MAX_EVENT_CHARS) {
      break;
    }
  }
  compacted.push("- ...packet truncated...");
  raw = compacted.join("\n").trim();
  return raw.slice(0, MAX_EVENT_CHARS);
}

function computeContinuityScore(stats: Omit<RehydrationPacketStats, "continuityScore">): number {
  const convoSignals = [
    stats.recentUserCount > 0,
    stats.recentAssistantCount > 0,
    stats.recentSystemCount > 0,
    stats.recentThinkingCount > 0,
  ].filter(Boolean).length;
  const sharedSignals = [
    stats.priorityEventCount > 0,
    stats.decisionEventCount > 0,
    stats.signalEventCount > 0,
    stats.teamSyncBulletCount > 0,
    stats.learningBulletCount > 0,
  ].filter(Boolean).length;
  const totalItems =
    stats.priorityEventCount +
    stats.decisionEventCount +
    stats.signalEventCount +
    stats.recentUserCount +
    stats.recentAssistantCount +
    stats.recentSystemCount +
    stats.recentThinkingCount +
    stats.teamSyncBulletCount +
    stats.learningBulletCount;
  const coverage = (convoSignals / 4) * 0.45 + (sharedSignals / 5) * 0.55;
  const density = Math.min(0.2, totalItems / 40);
  const score = Math.max(0, Math.min(1, coverage + density));
  return Number(score.toFixed(3));
}

async function appendRecallEvent(params: {
  sharedDir: string;
  sessionKey: string;
  timestampUtc: string;
  compactionCount?: number;
  packetChars: number;
  stats: RehydrationPacketStats;
}): Promise<void> {
  const eventsDir = path.join(params.sharedDir, "events");
  await fs.mkdir(eventsDir, { recursive: true });
  const eventPath = path.join(eventsDir, "recall-events.jsonl");
  const event = {
    schemaVersion: "mission-control.event.v1",
    eventType: "compaction_rehydration_enqueued",
    timestampUtc: params.timestampUtc,
    source: "compaction-rehydration.ts",
    sessionKey: params.sessionKey,
    compactionCount: params.compactionCount,
    packetChars: params.packetChars,
    ...params.stats,
  };
  await fs.appendFile(eventPath, `${JSON.stringify(event)}\n`, "utf8");
}

async function buildPacket(params: {
  sessionKey: string;
  sessionEntry?: SessionEntry;
  now: Date;
  sharedDir: string;
}): Promise<RehydrationPacketResult | null> {
  const records = await readTranscriptRecords(params.sessionEntry?.sessionFile);
  const recentUsers = pickRecent(
    records.filter((r) => r.role === "user" && r.text).map((r) => r.text),
    DEFAULT_RECENT_LIMIT,
  );
  const recentAssistants = pickRecent(
    records.filter((r) => r.role === "assistant" && r.text).map((r) => r.text),
    DEFAULT_RECENT_LIMIT,
  );
  const recentSystems = pickRecent(
    records.filter((r) => r.role === "system" && r.text).map((r) => r.text),
    10,
  );
  const recentThinking = pickRecent(
    records.filter((r) => r.role === "assistant").flatMap((r) => r.thinking),
    DEFAULT_RECENT_LIMIT,
  );

  const sharedDir = params.sharedDir;
  const eventsDir = path.join(sharedDir, "events");
  const nowMs = params.now.getTime();

  const priorityLines = await readRecentEventLines({
    filePath: path.join(eventsDir, "priority-events.jsonl"),
    nowMs,
    maxItems: DEFAULT_SHARED_LIMIT,
    formatter: (row) => {
      const priorities = Array.isArray(row.priorities)
        ? row.priorities
            .map((value) => (typeof value === "string" ? trimLine(value) : ""))
            .filter(Boolean)
        : [];
      if (priorities.length > 0) {
        return `priorities=${priorities.join(" | ")}`;
      }
      const priority = typeof row.priority === "string" ? row.priority : "";
      return priority ? `priority=${priority}` : null;
    },
  });
  const decisionLines = await readRecentEventLines({
    filePath: path.join(eventsDir, "decision-events.jsonl"),
    nowMs,
    maxItems: DEFAULT_SHARED_LIMIT,
    formatter: (row) => {
      const lane = typeof row.lane === "string" ? row.lane : "unknown";
      const decision = typeof row.decision === "string" ? row.decision : "unknown";
      const reason = typeof row.reason === "string" ? row.reason : "";
      return `lane=${lane} decision=${decision}${reason ? ` reason=${reason}` : ""}`;
    },
  });
  const signalLines = await readRecentEventLines({
    filePath: path.join(eventsDir, "signal-events.jsonl"),
    nowMs,
    maxItems: DEFAULT_SHARED_LIMIT,
    formatter: (row) => {
      const signal = typeof row.signal === "string" ? row.signal : "";
      const count = typeof row.count === "number" ? row.count : undefined;
      if (!signal) {
        return null;
      }
      return count ? `${signal} (lanes=${count})` : signal;
    },
  });

  const teamSyncBullets = await readRecentSummaryBullets(
    path.join(sharedDir, "TEAM_SYNC.md"),
    DEFAULT_SHARED_LIMIT,
  );
  const learningBullets = await readRecentSummaryBullets(
    path.join(sharedDir, "LEARNING_COMPOUND.md"),
    DEFAULT_SHARED_LIMIT,
  );

  const hasConversation =
    recentUsers.length > 0 ||
    recentAssistants.length > 0 ||
    recentSystems.length > 0 ||
    recentThinking.length > 0;
  const hasShared =
    priorityLines.length > 0 ||
    decisionLines.length > 0 ||
    signalLines.length > 0 ||
    teamSyncBullets.length > 0 ||
    learningBullets.length > 0;
  if (!hasConversation && !hasShared) {
    return null;
  }

  const lines: string[] = [
    "COMPACTION_REHYDRATION_PACKET",
    `session=${params.sessionKey}`,
    `generatedAtUtc=${params.now.toISOString()}`,
    ...renderSection("last24h.priority_events", priorityLines),
    ...renderSection("last24h.decision_events", decisionLines),
    ...renderSection("last24h.signal_events", signalLines),
    ...renderSection("recent.user_messages", recentUsers),
    ...renderSection("recent.assistant_messages", recentAssistants),
    ...renderSection("recent.system_messages", recentSystems),
    ...renderSection("recent.thinking_blocks", recentThinking),
    ...renderSection("shared.team_sync_bullets", teamSyncBullets),
    ...renderSection("shared.learning_compound_bullets", learningBullets),
    "Use this packet as continuity context after compaction. Prefer verified facts.",
  ];

  const statsBase = {
    priorityEventCount: priorityLines.length,
    decisionEventCount: decisionLines.length,
    signalEventCount: signalLines.length,
    recentUserCount: recentUsers.length,
    recentAssistantCount: recentAssistants.length,
    recentSystemCount: recentSystems.length,
    recentThinkingCount: recentThinking.length,
    teamSyncBulletCount: teamSyncBullets.length,
    learningBulletCount: learningBullets.length,
  };
  const stats: RehydrationPacketStats = {
    ...statsBase,
    continuityScore: computeContinuityScore(statsBase),
  };
  return {
    packet: compactPacket(lines),
    stats,
  };
}

export async function enqueueCompactionRehydrationForSession(params: {
  cfg?: OpenClawConfig;
  sessionKey?: string;
  sessionEntry?: SessionEntry;
  compactionCount?: number;
  sharedDir?: string;
  now?: Date;
  enabledOverride?: boolean;
}): Promise<boolean> {
  const sessionKey = params.sessionKey?.trim();
  if (!sessionKey) {
    return false;
  }
  if (!isEnabled(params.cfg, params.enabledOverride)) {
    return false;
  }
  const now = params.now ?? new Date();
  const sharedDir = sharedDirFromEnv(params.sharedDir);
  const packetResult = await buildPacket({
    sessionKey,
    sessionEntry: params.sessionEntry,
    now,
    sharedDir,
  }).catch(() => null);
  if (!packetResult) {
    return false;
  }
  const count =
    typeof params.compactionCount === "number" && Number.isFinite(params.compactionCount)
      ? Math.max(0, Math.floor(params.compactionCount))
      : undefined;
  const contextKey = count != null ? `compaction-rehydrate:${count}` : "compaction-rehydrate";
  enqueueSystemEvent(packetResult.packet, {
    sessionKey,
    contextKey,
  });
  await appendRecallEvent({
    sharedDir,
    sessionKey,
    timestampUtc: now.toISOString(),
    compactionCount: count,
    packetChars: packetResult.packet.length,
    stats: packetResult.stats,
  }).catch(() => undefined);
  return true;
}

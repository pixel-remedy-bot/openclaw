import fs from "node:fs/promises";
import path from "node:path";
import type { OpenClawConfig } from "../config/config.js";
import { resolveStateDir } from "../config/paths.js";
import { resolveAgentConfig } from "./agent-scope.js";

export type A2ATraceMode = "digest" | "trace" | "both";

export type ResolvedA2AAnnouncePolicy = {
  mode: A2ATraceMode;
  traceChannel?: string;
  traceTo?: string;
  traceAccountId?: string;
  includeTranscriptTurns: number;
};

export type A2ATraceEvent = {
  ts: string;
  schemaVersion?: "a2a-trace.v2";
  emittedAtMs?: number;
  event:
    | "subagent.complete"
    | "subagent.digest.delivered"
    | "subagent.digest.failed"
    | "subagent.trace.delivered"
    | "subagent.trace.failed";
  correlationId: string;
  runId: string;
  requesterSessionKey?: string;
  childSessionKey?: string;
  requesterAgentId?: string;
  targetAgentId?: string;
  outcome?: string;
  task?: string;
  label?: string;
  channel?: string;
  to?: string;
  accountId?: string;
  threadId?: string;
  note?: string;
  error?: string;
};

const writerQueues = new Map<string, Promise<void>>();

function clampTranscriptTurns(value: unknown): number {
  if (typeof value !== "number" || !Number.isFinite(value)) {
    return 6;
  }
  const rounded = Math.floor(value);
  if (rounded < 1) {
    return 1;
  }
  if (rounded > 24) {
    return 24;
  }
  return rounded;
}

function normalizeMode(value: unknown): A2ATraceMode {
  if (value === "trace" || value === "both" || value === "digest") {
    return value;
  }
  return "digest";
}

function parsePositiveInt(value: string | undefined): number | undefined {
  if (!value) {
    return undefined;
  }
  const n = Number.parseInt(value, 10);
  if (!Number.isFinite(n) || n <= 0) {
    return undefined;
  }
  return n;
}

export function resolveA2AAnnouncePolicy(params: {
  cfg: OpenClawConfig;
  requesterAgentId: string;
}): ResolvedA2AAnnouncePolicy {
  const env = process.env;
  const envModeRaw = env.OPENCLAW_A2A_TRACE_MODE?.trim();
  const envMode = envModeRaw ? normalizeMode(envModeRaw) : undefined;
  const envTraceChannel = env.OPENCLAW_A2A_TRACE_CHANNEL?.trim();
  const envTraceTo = env.OPENCLAW_A2A_TRACE_TO?.trim();
  const envTraceAccountId = env.OPENCLAW_A2A_TRACE_ACCOUNT_ID?.trim();
  const envIncludeTurns = parsePositiveInt(env.OPENCLAW_A2A_TRACE_TURNS);

  const defaults = params.cfg.agents?.defaults?.subagents?.announce;
  const agent = resolveAgentConfig(params.cfg, params.requesterAgentId)?.subagents?.announce;
  const mode = normalizeMode(envMode ?? agent?.mode ?? defaults?.mode);
  const traceChannel =
    envTraceChannel ||
    (typeof agent?.traceChannel === "string"
      ? agent.traceChannel.trim()
      : typeof defaults?.traceChannel === "string"
        ? defaults.traceChannel.trim()
        : "");
  const traceTo =
    envTraceTo ||
    (typeof agent?.traceTo === "string"
      ? agent.traceTo.trim()
      : typeof defaults?.traceTo === "string"
        ? defaults.traceTo.trim()
        : "");
  const traceAccountId =
    envTraceAccountId ||
    (typeof agent?.traceAccountId === "string"
      ? agent.traceAccountId.trim()
      : typeof defaults?.traceAccountId === "string"
        ? defaults.traceAccountId.trim()
        : "");
  const includeTranscriptTurns = clampTranscriptTurns(
    agent?.includeTranscriptTurns ?? defaults?.includeTranscriptTurns ?? envIncludeTurns,
  );
  return {
    mode,
    traceChannel: traceChannel || undefined,
    traceTo: traceTo || undefined,
    traceAccountId: traceAccountId || undefined,
    includeTranscriptTurns,
  };
}

function resolveA2ATracePath(env: NodeJS.ProcessEnv = process.env): string {
  return path.join(resolveStateDir(env), "logs", "a2a-trace.jsonl");
}

export function buildA2ATraceCorrelationId(runId: string): string {
  const safe = runId.trim() || "unknown";
  return `a2a:${safe}`;
}

export async function writeA2ATraceEvent(
  event: Omit<A2ATraceEvent, "ts">,
  env: NodeJS.ProcessEnv = process.env,
) {
  const filePath = resolveA2ATracePath(env);
  const nowMs = Date.now();
  const line = `${JSON.stringify({
    schemaVersion: "a2a-trace.v2",
    emittedAtMs: nowMs,
    ts: new Date(nowMs).toISOString(),
    ...event,
  })}\n`;
  const dir = path.dirname(filePath);
  const prev = writerQueues.get(filePath) ?? Promise.resolve();
  const next = prev
    .then(async () => {
      await fs.mkdir(dir, { recursive: true });
      await fs.appendFile(filePath, line, "utf8");
    })
    .catch(() => undefined);
  writerQueues.set(filePath, next);
  await next;
}

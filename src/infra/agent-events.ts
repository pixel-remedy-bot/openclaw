import fs from "node:fs/promises";
import path from "node:path";
import type { VerboseLevel } from "../auto-reply/thinking.js";
import { resolveStateDir } from "../config/paths.js";

export type AgentEventStream = "lifecycle" | "tool" | "assistant" | "error" | (string & {});

export type AgentEventPayload = {
  runId: string;
  seq: number;
  stream: AgentEventStream;
  ts: number;
  data: Record<string, unknown>;
  sessionKey?: string;
};

export type AgentRunContext = {
  sessionKey?: string;
  verboseLevel?: VerboseLevel;
  isHeartbeat?: boolean;
};

// Keep per-run counters so streams stay strictly monotonic per runId.
const seqByRun = new Map<string, number>();
const listeners = new Set<(evt: AgentEventPayload) => void>();
const runContextById = new Map<string, AgentRunContext>();
const writerQueues = new Map<string, Promise<void>>();

function queueWrite(filePath: string, op: () => Promise<void>) {
  const prev = writerQueues.get(filePath) ?? Promise.resolve();
  const next = prev.then(op).catch(() => undefined);
  writerQueues.set(filePath, next);
  return next;
}

function resolveAgentEventsPath(env: NodeJS.ProcessEnv = process.env): string {
  return path.join(resolveStateDir(env), "logs", "agent-events.jsonl");
}

function persistAgentEvent(evt: AgentEventPayload): void {
  const filePath = resolveAgentEventsPath();
  const dir = path.dirname(filePath);
  const payload = {
    schemaVersion: "agent-event.v1",
    emittedAtUtc: new Date(evt.ts).toISOString(),
    emittedAtMs: evt.ts,
    runId: evt.runId,
    seq: evt.seq,
    stream: evt.stream,
    sessionKey: evt.sessionKey,
    correlationId:
      typeof evt.data?.correlationId === "string" ? (evt.data.correlationId as string) : undefined,
    data: evt.data,
  };
  const line = `${JSON.stringify(payload)}\n`;
  void queueWrite(filePath, async () => {
    await fs.mkdir(dir, { recursive: true });
    await fs.appendFile(filePath, line, "utf8");
  });
}

export function registerAgentRunContext(runId: string, context: AgentRunContext) {
  if (!runId) {
    return;
  }
  const existing = runContextById.get(runId);
  if (!existing) {
    runContextById.set(runId, { ...context });
    return;
  }
  if (context.sessionKey && existing.sessionKey !== context.sessionKey) {
    existing.sessionKey = context.sessionKey;
  }
  if (context.verboseLevel && existing.verboseLevel !== context.verboseLevel) {
    existing.verboseLevel = context.verboseLevel;
  }
  if (context.isHeartbeat !== undefined && existing.isHeartbeat !== context.isHeartbeat) {
    existing.isHeartbeat = context.isHeartbeat;
  }
}

export function getAgentRunContext(runId: string) {
  return runContextById.get(runId);
}

export function clearAgentRunContext(runId: string) {
  runContextById.delete(runId);
}

export function resetAgentRunContextForTest() {
  runContextById.clear();
}

export function emitAgentEvent(event: Omit<AgentEventPayload, "seq" | "ts">) {
  const nextSeq = (seqByRun.get(event.runId) ?? 0) + 1;
  seqByRun.set(event.runId, nextSeq);
  const context = runContextById.get(event.runId);
  const sessionKey =
    typeof event.sessionKey === "string" && event.sessionKey.trim()
      ? event.sessionKey
      : context?.sessionKey;
  const enriched: AgentEventPayload = {
    ...event,
    sessionKey,
    seq: nextSeq,
    ts: Date.now(),
  };
  persistAgentEvent(enriched);
  for (const listener of listeners) {
    try {
      listener(enriched);
    } catch {
      /* ignore */
    }
  }
}

export function onAgentEvent(listener: (evt: AgentEventPayload) => void) {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

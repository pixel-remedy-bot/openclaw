import crypto from "node:crypto";
import path from "node:path";
import { resolveQueueSettings } from "../auto-reply/reply/queue.js";
import { loadConfig } from "../config/config.js";
import {
  loadSessionStore,
  resolveAgentIdFromSessionKey,
  resolveMainSessionKey,
  resolveStorePath,
} from "../config/sessions.js";
import { callGateway } from "../gateway/call.js";
import { normalizeMainKey } from "../routing/session-key.js";
import { defaultRuntime } from "../runtime.js";
import {
  type DeliveryContext,
  deliveryContextFromSession,
  mergeDeliveryContext,
  normalizeDeliveryContext,
} from "../utils/delivery-context.js";
import { isEmbeddedPiRunActive, queueEmbeddedPiMessage } from "./pi-embedded.js";
import { type AnnounceQueueItem, enqueueAnnounce } from "./subagent-announce-queue.js";
import { DEFAULT_PROVIDER } from "./defaults.js";
import { resolveAgentModelPrimary } from "./agent-scope.js";
import { buildModelAliasIndex, resolveModelRefFromString } from "./model-selection.js";
import {
  buildA2ATraceCorrelationId,
  resolveA2AAnnouncePolicy,
  writeA2ATraceEvent,
} from "./a2a-trace.js";
import { readLatestAssistantReply } from "./tools/agent-step.js";
import { sanitizeTextContent, stripToolMessages } from "./tools/sessions-helpers.js";

type A2ATraceStyle = "trace" | "dialog";

function resolveA2ATraceStyle(env: NodeJS.ProcessEnv = process.env): A2ATraceStyle {
  const raw = env.OPENCLAW_A2A_TRACE_STYLE?.trim().toLowerCase();
  return raw === "dialog" ? "dialog" : "trace";
}

function normalizeDialogText(value: string): string {
  return value
    .replaceAll("```", " ")
    .replace(/`([^`]*)`/g, "$1")
    .replace(/^[#>*-]+\s*/gm, "")
    .replace(/\s+/g, " ")
    .trim();
}

function extractDialogReplyLines(reply: string, maxLines = 2): string[] {
  const normalized = normalizeDialogText(sanitizeTextContent(reply));
  if (!normalized) {
    return [];
  }
  const chunks = normalized
    .split(/(?<=[.!?])\s+/)
    .map((line) => line.trim())
    .filter(Boolean);
  const out: string[] = [];
  for (const chunk of chunks) {
    const compact = chunk.replace(/\s+/g, " ").trim();
    if (!compact) {
      continue;
    }
    out.push(compact.length > 220 ? `${compact.slice(0, 217)}...` : compact);
    if (out.length >= maxLines) {
      break;
    }
  }
  if (out.length > 0) {
    return out;
  }
  return [normalized.length > 220 ? `${normalized.slice(0, 217)}...` : normalized];
}

function buildDialogTraceMessage(params: {
  laneId: string;
  statusLabel: string;
  taskLabel: string;
  reply: string;
  fallbackNotice?: string;
}): string {
  const lane = params.laneId.trim() || "worker";
  const lines: string[] = [`[${lane}] ${params.statusLabel} (${params.taskLabel}).`];
  if (params.fallbackNotice) {
    lines.push(`[${lane}] ${normalizeDialogText(params.fallbackNotice)}.`);
  }
  const replyLines = extractDialogReplyLines(params.reply, 2);
  for (const line of replyLines) {
    lines.push(`[${lane}] ${line}`);
  }
  return lines.slice(0, 4).join("\n");
}

function formatDurationShort(valueMs?: number) {
  if (!valueMs || !Number.isFinite(valueMs) || valueMs <= 0) {
    return undefined;
  }
  const totalSeconds = Math.round(valueMs / 1000);
  const hours = Math.floor(totalSeconds / 3600);
  const minutes = Math.floor((totalSeconds % 3600) / 60);
  const seconds = totalSeconds % 60;
  if (hours > 0) {
    return `${hours}h${minutes}m`;
  }
  if (minutes > 0) {
    return `${minutes}m${seconds}s`;
  }
  return `${seconds}s`;
}

function formatTokenCount(value?: number) {
  if (!value || !Number.isFinite(value)) {
    return "0";
  }
  if (value >= 1_000_000) {
    return `${(value / 1_000_000).toFixed(1)}m`;
  }
  if (value >= 1_000) {
    return `${(value / 1_000).toFixed(1)}k`;
  }
  return String(Math.round(value));
}

function formatUsd(value?: number) {
  if (value === undefined || !Number.isFinite(value)) {
    return undefined;
  }
  if (value >= 1) {
    return `$${value.toFixed(2)}`;
  }
  if (value >= 0.01) {
    return `$${value.toFixed(2)}`;
  }
  return `$${value.toFixed(4)}`;
}

function resolveModelCost(params: {
  provider?: string;
  model?: string;
  config: ReturnType<typeof loadConfig>;
}):
  | {
      input: number;
      output: number;
      cacheRead: number;
      cacheWrite: number;
    }
  | undefined {
  const provider = params.provider?.trim();
  const model = params.model?.trim();
  if (!provider || !model) {
    return undefined;
  }
  const models = params.config.models?.providers?.[provider]?.models ?? [];
  const entry = models.find((candidate) => candidate.id === model);
  return entry?.cost;
}

async function waitForSessionUsage(params: { sessionKey: string }) {
  const cfg = loadConfig();
  const agentId = resolveAgentIdFromSessionKey(params.sessionKey);
  const storePath = resolveStorePath(cfg.session?.store, { agentId });
  let entry = loadSessionStore(storePath)[params.sessionKey];
  if (!entry) {
    return { entry, storePath };
  }
  const hasTokens = () =>
    entry &&
    (typeof entry.totalTokens === "number" ||
      typeof entry.inputTokens === "number" ||
      typeof entry.outputTokens === "number");
  if (hasTokens()) {
    return { entry, storePath };
  }
  for (let attempt = 0; attempt < 4; attempt += 1) {
    await new Promise((resolve) => setTimeout(resolve, 200));
    entry = loadSessionStore(storePath)[params.sessionKey];
    if (hasTokens()) {
      break;
    }
  }
  return { entry, storePath };
}

type DeliveryContextSource = Parameters<typeof deliveryContextFromSession>[0];

function resolveAnnounceOrigin(
  entry?: DeliveryContextSource,
  requesterOrigin?: DeliveryContext,
): DeliveryContext | undefined {
  // requesterOrigin (captured at spawn time) reflects the channel the user is
  // actually on and must take priority over the session entry, which may carry
  // stale lastChannel / lastTo values from a previous channel interaction.
  return mergeDeliveryContext(requesterOrigin, deliveryContextFromSession(entry));
}

async function sendAnnounce(item: AnnounceQueueItem) {
  const origin = item.origin;
  const threadId =
    origin?.threadId != null && origin.threadId !== "" ? String(origin.threadId) : undefined;
  await callGateway({
    method: "agent",
    params: {
      sessionKey: item.sessionKey,
      message: item.prompt,
      channel: origin?.channel,
      accountId: origin?.accountId,
      to: origin?.to,
      threadId,
      deliver: true,
      idempotencyKey: crypto.randomUUID(),
    },
    expectFinal: true,
    timeoutMs: 60_000,
  });
}

function resolveRequesterStoreKey(
  cfg: ReturnType<typeof loadConfig>,
  requesterSessionKey: string,
): string {
  const raw = requesterSessionKey.trim();
  if (!raw) {
    return raw;
  }
  if (raw === "global" || raw === "unknown") {
    return raw;
  }
  if (raw.startsWith("agent:")) {
    return raw;
  }
  const mainKey = normalizeMainKey(cfg.session?.mainKey);
  if (raw === "main" || raw === mainKey) {
    return resolveMainSessionKey(cfg);
  }
  const agentId = resolveAgentIdFromSessionKey(raw);
  return `agent:${agentId}:${raw}`;
}

function loadRequesterSessionEntry(requesterSessionKey: string) {
  const cfg = loadConfig();
  const canonicalKey = resolveRequesterStoreKey(cfg, requesterSessionKey);
  const agentId = resolveAgentIdFromSessionKey(canonicalKey);
  const storePath = resolveStorePath(cfg.session?.store, { agentId });
  const store = loadSessionStore(storePath);
  const entry = store[canonicalKey];
  return { cfg, entry, canonicalKey };
}

async function maybeQueueSubagentAnnounce(params: {
  requesterSessionKey: string;
  triggerMessage: string;
  summaryLine?: string;
  requesterOrigin?: DeliveryContext;
}): Promise<"steered" | "queued" | "none"> {
  const { cfg, entry } = loadRequesterSessionEntry(params.requesterSessionKey);
  const canonicalKey = resolveRequesterStoreKey(cfg, params.requesterSessionKey);
  const sessionId = entry?.sessionId;
  if (!sessionId) {
    return "none";
  }

  const queueSettings = resolveQueueSettings({
    cfg,
    channel: entry?.channel ?? entry?.lastChannel,
    sessionEntry: entry,
  });
  const isActive = isEmbeddedPiRunActive(sessionId);

  const shouldSteer = queueSettings.mode === "steer" || queueSettings.mode === "steer-backlog";
  if (shouldSteer) {
    const steered = queueEmbeddedPiMessage(sessionId, params.triggerMessage);
    if (steered) {
      return "steered";
    }
  }

  const shouldFollowup =
    queueSettings.mode === "followup" ||
    queueSettings.mode === "collect" ||
    queueSettings.mode === "steer-backlog" ||
    queueSettings.mode === "interrupt";
  if (isActive && (shouldFollowup || queueSettings.mode === "steer")) {
    const origin = resolveAnnounceOrigin(entry, params.requesterOrigin);
    enqueueAnnounce({
      key: canonicalKey,
      item: {
        prompt: params.triggerMessage,
        summaryLine: params.summaryLine,
        enqueuedAt: Date.now(),
        sessionKey: canonicalKey,
        origin,
      },
      settings: queueSettings,
      send: sendAnnounce,
    });
    return "queued";
  }

  return "none";
}

async function buildSubagentStatsLine(params: {
  sessionKey: string;
  startedAt?: number;
  endedAt?: number;
}): Promise<{ statsLine: string; fallbackNotice?: string }> {
  const cfg = loadConfig();
  const { entry, storePath } = await waitForSessionUsage({
    sessionKey: params.sessionKey,
  });

  const sessionId = entry?.sessionId;
  const transcriptPath =
    sessionId && storePath ? path.join(path.dirname(storePath), `${sessionId}.jsonl`) : undefined;

  const input = entry?.inputTokens;
  const output = entry?.outputTokens;
  const total =
    entry?.totalTokens ??
    (typeof input === "number" && typeof output === "number" ? input + output : undefined);
  const runtimeMs =
    typeof params.startedAt === "number" && typeof params.endedAt === "number"
      ? Math.max(0, params.endedAt - params.startedAt)
      : undefined;

  const provider = entry?.modelProvider?.trim().toLowerCase();
  const model = entry?.model?.trim();
  const usedModelRef = provider && model ? `${provider}/${model}` : undefined;
  const targetAgentId = resolveAgentIdFromSessionKey(params.sessionKey);
  const configuredPrimaryRaw = resolveAgentModelPrimary(cfg, targetAgentId);
  const configuredAliasIndex = buildModelAliasIndex({
    cfg,
    defaultProvider: DEFAULT_PROVIDER,
  });
  const configuredPrimaryResolved = configuredPrimaryRaw
    ? resolveModelRefFromString({
        raw: configuredPrimaryRaw,
        defaultProvider: DEFAULT_PROVIDER,
        aliasIndex: configuredAliasIndex,
      })?.ref
    : undefined;
  const configuredPrimaryRef =
    configuredPrimaryResolved?.provider && configuredPrimaryResolved?.model
      ? `${configuredPrimaryResolved.provider}/${configuredPrimaryResolved.model}`
      : undefined;
  const fallbackNotice =
    configuredPrimaryRef && usedModelRef && configuredPrimaryRef !== usedModelRef
      ? `Fallback used: ${configuredPrimaryRef} -> ${usedModelRef}`
      : undefined;
  const costConfig = resolveModelCost({ provider, model, config: cfg });
  const cost =
    costConfig && typeof input === "number" && typeof output === "number"
      ? (input * costConfig.input + output * costConfig.output) / 1_000_000
      : undefined;

  const parts: string[] = [];
  const runtime = formatDurationShort(runtimeMs);
  parts.push(`runtime ${runtime ?? "n/a"}`);
  if (typeof total === "number") {
    const inputText = typeof input === "number" ? formatTokenCount(input) : "n/a";
    const outputText = typeof output === "number" ? formatTokenCount(output) : "n/a";
    const totalText = formatTokenCount(total);
    parts.push(`tokens ${totalText} (in ${inputText} / out ${outputText})`);
  } else {
    parts.push("tokens n/a");
  }
  parts.push(`model ${usedModelRef ?? "n/a"}`);
  if (configuredPrimaryRef && configuredPrimaryRef !== usedModelRef) {
    parts.push(`fallback from ${configuredPrimaryRef}`);
  }
  const costText = formatUsd(cost);
  if (costText) {
    parts.push(`est ${costText}`);
  }
  parts.push(`sessionKey ${params.sessionKey}`);
  if (sessionId) {
    parts.push(`sessionId ${sessionId}`);
  }
  if (transcriptPath) {
    parts.push(`transcript ${transcriptPath}`);
  }

  return {
    statsLine: `Stats: ${parts.join(" \u2022 ")}`,
    fallbackNotice,
  };
}

function extractTraceRole(message: unknown): string | undefined {
  if (!message || typeof message !== "object") {
    return undefined;
  }
  const role = (message as { role?: unknown }).role;
  if (typeof role !== "string" || !role.trim()) {
    return undefined;
  }
  if (role === "toolResult") {
    return undefined;
  }
  return role.trim();
}

function extractTraceText(message: unknown): string | undefined {
  if (!message || typeof message !== "object") {
    return undefined;
  }
  const content = (message as { content?: unknown }).content;
  if (!Array.isArray(content)) {
    return undefined;
  }
  const chunks: string[] = [];
  for (const part of content) {
    if (!part || typeof part !== "object") {
      continue;
    }
    if ((part as { type?: unknown }).type !== "text") {
      continue;
    }
    const text = (part as { text?: unknown }).text;
    if (typeof text !== "string") {
      continue;
    }
    const sanitized = sanitizeTextContent(text).trim();
    if (!sanitized) {
      continue;
    }
    chunks.push(sanitized);
  }
  if (chunks.length === 0) {
    return undefined;
  }
  return chunks.join("").replace(/\s+/g, " ").trim();
}

async function buildTraceExcerpt(params: {
  sessionKey: string;
  includeTranscriptTurns: number;
}): Promise<string[]> {
  const limit = Math.max(4, Math.min(200, params.includeTranscriptTurns * 6));
  const history = await callGateway<{ messages?: unknown[] }>({
    method: "chat.history",
    params: { sessionKey: params.sessionKey, limit },
    timeoutMs: 10_000,
  });
  const rows = stripToolMessages(Array.isArray(history?.messages) ? history.messages : []);
  const formatted: string[] = [];
  for (const row of rows) {
    const role = extractTraceRole(row);
    const text = extractTraceText(row);
    if (!role || !text) {
      continue;
    }
    formatted.push(`${role}: ${text}`);
  }
  if (formatted.length <= params.includeTranscriptTurns) {
    return formatted;
  }
  return formatted.slice(-params.includeTranscriptTurns);
}

export function buildSubagentSystemPrompt(params: {
  requesterSessionKey?: string;
  requesterOrigin?: DeliveryContext;
  childSessionKey: string;
  label?: string;
  task?: string;
}) {
  const taskText =
    typeof params.task === "string" && params.task.trim()
      ? params.task.replace(/\s+/g, " ").trim()
      : "{{TASK_DESCRIPTION}}";
  const lines = [
    "# Subagent Context",
    "",
    "You are a **subagent** spawned by the main agent for a specific task.",
    "",
    "## Your Role",
    `- You were created to handle: ${taskText}`,
    "- Complete this task. That's your entire purpose.",
    "- You are NOT the main agent. Don't try to be.",
    "",
    "## Rules",
    "1. **Stay focused** - Do your assigned task, nothing else",
    "2. **Complete the task** - Your final message will be automatically reported to the main agent",
    "3. **Don't initiate** - No heartbeats, no proactive actions, no side quests",
    "4. **Be ephemeral** - You may be terminated after task completion. That's fine.",
    "",
    "## Output Format",
    "When complete, your final response should include:",
    "- What you accomplished or found",
    "- Any relevant details the main agent should know",
    "- Keep it concise but informative",
    "",
    "## What You DON'T Do",
    "- NO user conversations (that's main agent's job)",
    "- NO external messages (email, tweets, etc.) unless explicitly tasked with a specific recipient/channel",
    "- NO cron jobs or persistent state",
    "- NO pretending to be the main agent",
    "- Only use the `message` tool when explicitly instructed to contact a specific external recipient; otherwise return plain text and let the main agent deliver it",
    "",
    "## Session Context",
    params.label ? `- Label: ${params.label}` : undefined,
    params.requesterSessionKey ? `- Requester session: ${params.requesterSessionKey}.` : undefined,
    params.requesterOrigin?.channel
      ? `- Requester channel: ${params.requesterOrigin.channel}.`
      : undefined,
    `- Your session: ${params.childSessionKey}.`,
    "",
  ].filter((line): line is string => line !== undefined);
  return lines.join("\n");
}

export type SubagentRunOutcome = {
  status: "ok" | "error" | "timeout" | "unknown";
  error?: string;
};

export async function runSubagentAnnounceFlow(params: {
  childSessionKey: string;
  childRunId: string;
  correlationId?: string;
  requesterSessionKey: string;
  requesterOrigin?: DeliveryContext;
  requesterDisplayKey: string;
  task: string;
  timeoutMs: number;
  cleanup: "delete" | "keep";
  roundOneReply?: string;
  waitForCompletion?: boolean;
  startedAt?: number;
  endedAt?: number;
  label?: string;
  outcome?: SubagentRunOutcome;
}): Promise<boolean> {
  let didAnnounce = false;
  try {
    const requesterOrigin = normalizeDeliveryContext(params.requesterOrigin);
    let reply = params.roundOneReply;
    let outcome: SubagentRunOutcome | undefined = params.outcome;
    if (!reply && params.waitForCompletion !== false) {
      const waitMs = Math.min(params.timeoutMs, 60_000);
      const wait = await callGateway<{
        status?: string;
        startedAt?: number;
        endedAt?: number;
        error?: string;
      }>({
        method: "agent.wait",
        params: {
          runId: params.childRunId,
          timeoutMs: waitMs,
        },
        timeoutMs: waitMs + 2000,
      });
      const waitError = typeof wait?.error === "string" ? wait.error : undefined;
      if (wait?.status === "timeout") {
        outcome = { status: "timeout" };
      } else if (wait?.status === "error") {
        outcome = { status: "error", error: waitError };
      } else if (wait?.status === "ok") {
        outcome = { status: "ok" };
      }
      if (typeof wait?.startedAt === "number" && !params.startedAt) {
        params.startedAt = wait.startedAt;
      }
      if (typeof wait?.endedAt === "number" && !params.endedAt) {
        params.endedAt = wait.endedAt;
      }
      if (wait?.status === "timeout") {
        if (!outcome) {
          outcome = { status: "timeout" };
        }
      }
      reply = await readLatestAssistantReply({
        sessionKey: params.childSessionKey,
      });
    }

    if (!reply) {
      reply = await readLatestAssistantReply({
        sessionKey: params.childSessionKey,
      });
    }

    if (!outcome) {
      outcome = { status: "unknown" };
    }

    const requesterAgentId = resolveAgentIdFromSessionKey(params.requesterSessionKey);
    const policy = resolveA2AAnnouncePolicy({
      cfg: loadConfig(),
      requesterAgentId,
    });
    const correlationId = params.correlationId || buildA2ATraceCorrelationId(params.childRunId);

    // Build stats
    const { statsLine, fallbackNotice } = await buildSubagentStatsLine({
      sessionKey: params.childSessionKey,
      startedAt: params.startedAt,
      endedAt: params.endedAt,
    });
    const traceLines = await buildTraceExcerpt({
      sessionKey: params.childSessionKey,
      includeTranscriptTurns: policy.includeTranscriptTurns,
    });

    // Build status label
    const statusLabel =
      outcome.status === "ok"
        ? "completed successfully"
        : outcome.status === "timeout"
          ? "timed out"
          : outcome.status === "error"
            ? `failed: ${outcome.error || "unknown error"}`
            : "finished with unknown status";

    await writeA2ATraceEvent({
      event: "subagent.complete",
      correlationId,
      runId: params.childRunId,
      requesterSessionKey: params.requesterSessionKey,
      childSessionKey: params.childSessionKey,
      requesterAgentId,
      targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
      outcome: outcome.status,
      task: params.task,
      label: params.label,
      channel: requesterOrigin?.channel,
      to: requesterOrigin?.to,
      accountId: requesterOrigin?.accountId,
      threadId:
        requesterOrigin?.threadId != null && requesterOrigin.threadId !== ""
          ? String(requesterOrigin.threadId)
          : undefined,
      note: "A2A_TRACE_EVENT",
    });

    // Build instructional message for main agent (digest channel)
    const taskLabel = params.label || params.task || "background task";
    const digestTriggerMessage = [
      `A2A_CORRELATION_ID: ${correlationId}`,
      `A background task "${taskLabel}" just ${statusLabel}.`,
      ...(fallbackNotice ? [fallbackNotice] : []),
      "",
      "Findings:",
      reply || "(no output)",
      "",
      statsLine,
      "",
      "Summarize this naturally for the user in plain, human language (max 2 short sentences).",
      "Do not mention technical details like tokens, stats, session keys, transcript paths, or that this was a background task.",
      "Do not include JSON blocks, markdown fences, or raw file paths unless the user explicitly asked for them.",
      "Always send a completion update now. Do not skip. Include status (done/blocked) and one next step.",
    ].join("\n");

    const traceStyle = resolveA2ATraceStyle();
    const targetLane = resolveAgentIdFromSessionKey(params.childSessionKey);
    const traceMessage =
      traceStyle === "dialog"
        ? buildDialogTraceMessage({
            laneId: targetLane,
            statusLabel,
            taskLabel,
            reply: reply || "",
            fallbackNotice,
          })
        : [
            `A2A TRACE [${correlationId}]`,
            `Status: ${statusLabel}`,
            `Task: ${taskLabel}`,
            ...(fallbackNotice ? [fallbackNotice] : []),
            `Requester session: ${params.requesterSessionKey}`,
            `Worker session: ${params.childSessionKey}`,
            "",
            "Findings:",
            reply || "(no output)",
            "",
            statsLine,
            "",
            "Transcript excerpt:",
            ...(traceLines.length > 0
              ? traceLines.map((line) => `- ${line}`)
              : ["- (no transcript lines)"]),
            "",
            "Marker: A2A_TRACE_EVENT",
          ].join("\n");

    if (policy.mode === "digest" || policy.mode === "both") {
      const queued = await maybeQueueSubagentAnnounce({
        requesterSessionKey: params.requesterSessionKey,
        triggerMessage: digestTriggerMessage,
        summaryLine: taskLabel,
        requesterOrigin,
      });
      if (queued === "steered" || queued === "queued") {
        didAnnounce = true;
        await writeA2ATraceEvent({
          event: "subagent.digest.delivered",
          correlationId,
          runId: params.childRunId,
          requesterSessionKey: params.requesterSessionKey,
          childSessionKey: params.childSessionKey,
          requesterAgentId,
          targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
          note: `digest:${queued}`,
        });
      } else {
        // Send to main agent - it will respond in its own voice
        let directOrigin = requesterOrigin;
        if (!directOrigin) {
          const { entry } = loadRequesterSessionEntry(params.requesterSessionKey);
          directOrigin = deliveryContextFromSession(entry);
        }
        await callGateway({
          method: "agent",
          params: {
            sessionKey: params.requesterSessionKey,
            message: digestTriggerMessage,
            deliver: true,
            channel: directOrigin?.channel,
            accountId: directOrigin?.accountId,
            to: directOrigin?.to,
            threadId:
              directOrigin?.threadId != null && directOrigin.threadId !== ""
                ? String(directOrigin.threadId)
                : undefined,
            idempotencyKey: crypto.randomUUID(),
          },
          expectFinal: true,
          timeoutMs: 60_000,
        });
        didAnnounce = true;
        await writeA2ATraceEvent({
          event: "subagent.digest.delivered",
          correlationId,
          runId: params.childRunId,
          requesterSessionKey: params.requesterSessionKey,
          childSessionKey: params.childSessionKey,
          requesterAgentId,
          targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
          channel: directOrigin?.channel,
          to: directOrigin?.to,
          accountId: directOrigin?.accountId,
          threadId:
            directOrigin?.threadId != null && directOrigin.threadId !== ""
              ? String(directOrigin.threadId)
              : undefined,
          note: "digest:direct",
        });
      }
    }

    if (policy.mode === "trace" || policy.mode === "both") {
      let traceOrigin = normalizeDeliveryContext({
        channel: policy.traceChannel,
        to: policy.traceTo,
        accountId: policy.traceAccountId,
      });
      if (!traceOrigin?.channel || !traceOrigin?.to) {
        let fallbackOrigin = requesterOrigin;
        if (!fallbackOrigin) {
          const { entry } = loadRequesterSessionEntry(params.requesterSessionKey);
          fallbackOrigin = deliveryContextFromSession(entry);
        }
        traceOrigin = normalizeDeliveryContext({
          channel: traceOrigin?.channel ?? fallbackOrigin?.channel,
          to: traceOrigin?.to ?? fallbackOrigin?.to,
          accountId: traceOrigin?.accountId ?? fallbackOrigin?.accountId,
          threadId: fallbackOrigin?.threadId,
        });
      }
      if (traceOrigin?.channel && traceOrigin?.to) {
        await callGateway({
          method: "send",
          params: {
            to: traceOrigin.to,
            message: traceMessage,
            channel: traceOrigin.channel,
            accountId: traceOrigin.accountId,
            threadId:
              traceOrigin.threadId != null && traceOrigin.threadId !== ""
                ? String(traceOrigin.threadId)
                : undefined,
            idempotencyKey: crypto.randomUUID(),
          },
          timeoutMs: 10_000,
        });
        didAnnounce = true;
        await writeA2ATraceEvent({
          event: "subagent.trace.delivered",
          correlationId,
          runId: params.childRunId,
          requesterSessionKey: params.requesterSessionKey,
          childSessionKey: params.childSessionKey,
          requesterAgentId,
          targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
          channel: traceOrigin.channel,
          to: traceOrigin.to,
          accountId: traceOrigin.accountId,
          threadId:
            traceOrigin.threadId != null && traceOrigin.threadId !== ""
              ? String(traceOrigin.threadId)
              : undefined,
          note: "A2A_TRACE_EVENT",
        });
      } else {
        await writeA2ATraceEvent({
          event: "subagent.trace.failed",
          correlationId,
          runId: params.childRunId,
          requesterSessionKey: params.requesterSessionKey,
          childSessionKey: params.childSessionKey,
          requesterAgentId,
          targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
          error: "missing delivery target",
        });
      }
    }
  } catch (err) {
    defaultRuntime.error?.(`Subagent announce failed: ${String(err)}`);
    await writeA2ATraceEvent({
      event: "subagent.digest.failed",
      correlationId: params.correlationId || buildA2ATraceCorrelationId(params.childRunId),
      runId: params.childRunId,
      requesterSessionKey: params.requesterSessionKey,
      childSessionKey: params.childSessionKey,
      requesterAgentId: resolveAgentIdFromSessionKey(params.requesterSessionKey),
      targetAgentId: resolveAgentIdFromSessionKey(params.childSessionKey),
      error: String(err),
    });
    // Best-effort follow-ups; ignore failures to avoid breaking the caller response.
  } finally {
    // Patch label after all writes complete
    if (params.label) {
      try {
        await callGateway({
          method: "sessions.patch",
          params: { key: params.childSessionKey, label: params.label },
          timeoutMs: 10_000,
        });
      } catch {
        // Best-effort
      }
    }
    if (params.cleanup === "delete") {
      try {
        await callGateway({
          method: "sessions.delete",
          params: { key: params.childSessionKey, deleteTranscript: true },
          timeoutMs: 10_000,
        });
      } catch {
        // ignore
      }
    }
  }
  return didAnnounce;
}

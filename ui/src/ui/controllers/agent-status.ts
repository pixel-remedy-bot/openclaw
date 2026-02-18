import type { GatewayBrowserClient } from "../gateway.ts";
import type { AgentsFilesGetResult } from "../types.ts";
import type { AgentStatusSnapshot, AgentStatusState } from "../ui-types.ts";

export type AgentStatusStateStore = {
  client: GatewayBrowserClient | null;
  connected: boolean;
  agentStatusLoading: boolean;
  agentStatusError: string | null;
  agentStatusById: Record<string, AgentStatusSnapshot>;
  agentStatusUpdatedAt: number | null;
};

function resolveStatusFromContent(content: string, updatedAtMs: number | null): AgentStatusState {
  const normalized = content.trim().toLowerCase();
  if (!normalized) {
    return "unknown";
  }

  const statusLineMatch = normalized.match(/^\s*status\s*[:\-]\s*(.+)$/im);
  const statusToken = statusLineMatch?.[1]?.trim() ?? "";

  if (statusToken) {
    if (
      statusToken.startsWith("blocked") ||
      statusToken.startsWith("stalled") ||
      statusToken.startsWith("zablok") ||
      statusToken.startsWith("blokad")
    ) {
      return "stalled";
    }
    if (
      statusToken.startsWith("working") ||
      statusToken.startsWith("in_progress") ||
      statusToken.startsWith("in progress") ||
      statusToken.startsWith("w toku")
    ) {
      return "working";
    }
    if (
      statusToken.startsWith("idle") ||
      statusToken.startsWith("done") ||
      statusToken.startsWith("completed") ||
      statusToken.startsWith("zakon")
    ) {
      return "idle";
    }
  }

  if (updatedAtMs && Date.now() - updatedAtMs < 5 * 60 * 1000) {
    return "working";
  }
  return "idle";
}

function pickSummary(content: string): string {
  const lines = content
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter(Boolean);
  if (lines.length === 0) {
    return "No summary yet";
  }
  for (const line of lines) {
    const match = line.match(/^(?:\-|\*)?\s*(?:task|zadanie|current task|aktualne zadanie)\s*[:\-]\s*(.+)$/i);
    if (match?.[1]) {
      return match[1].trim().slice(0, 160);
    }
  }
  for (const line of lines) {
    const cleaned = line.replace(/^#+\s*/, "").trim();
    if (cleaned.length >= 6 && cleaned.length <= 160) {
      return cleaned;
    }
  }
  return lines[0].slice(0, 160);
}

async function fetchWorkingFile(
  client: GatewayBrowserClient,
  agentId: string,
): Promise<{ content: string; updatedAtMs: number | null; missing: boolean }> {
  const res = await client.request<AgentsFilesGetResult | null>("agents.files.get", {
    agentId,
    name: "HEARTBEAT.md",
  });
  if (!res?.file || res.file.missing) {
    return { content: "", updatedAtMs: null, missing: true };
  }
  return {
    content: res.file.content ?? "",
    updatedAtMs: res.file.updatedAtMs ?? null,
    missing: false,
  };
}

export async function loadAgentStatusSnapshot(state: AgentStatusStateStore, agentIds: string[]) {
  if (!state.client || !state.connected || state.agentStatusLoading) {
    return;
  }
  state.agentStatusLoading = true;
  state.agentStatusError = null;
  try {
    const results = await Promise.allSettled(
      agentIds.map(async (agentId) => {
        const file = await fetchWorkingFile(state.client as GatewayBrowserClient, agentId);
        const summary = file.missing ? "HEARTBEAT.md missing" : pickSummary(file.content);
        const status = file.missing ? "unknown" : resolveStatusFromContent(file.content, file.updatedAtMs);
        const snapshot: AgentStatusSnapshot = {
          agentId,
          summary,
          status,
          updatedAtMs: file.updatedAtMs,
        };
        return snapshot;
      }),
    );
    const next: Record<string, AgentStatusSnapshot> = { ...state.agentStatusById };
    for (const result of results) {
      if (result.status === "fulfilled") {
        next[result.value.agentId] = result.value;
      } else {
        state.agentStatusError = result.reason ? String(result.reason) : "Failed to load status";
      }
    }
    state.agentStatusById = next;
    state.agentStatusUpdatedAt = Date.now();
  } catch (err) {
    state.agentStatusError = String(err);
  } finally {
    state.agentStatusLoading = false;
  }
}

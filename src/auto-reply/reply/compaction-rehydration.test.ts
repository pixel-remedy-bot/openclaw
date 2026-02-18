import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { peekSystemEvents, resetSystemEventsForTest } from "../../infra/system-events.js";
import { enqueueCompactionRehydrationForSession } from "./compaction-rehydration.js";

async function createSessionTranscriptFile(tmpDir: string): Promise<string> {
  const sessionFile = path.join(tmpDir, "session.jsonl");
  const lines = [
    JSON.stringify({
      type: "session",
      id: "sess-1",
      timestamp: "2026-02-12T12:00:00.000Z",
      cwd: tmpDir,
    }),
    JSON.stringify({
      type: "message",
      message: {
        role: "user",
        content: [{ type: "text", text: "Need status update for Telegram rollout." }],
        timestamp: Date.parse("2026-02-12T12:01:00.000Z"),
      },
    }),
    JSON.stringify({
      type: "message",
      message: {
        role: "assistant",
        content: [
          { type: "thinking", thinking: "Need compare rollout blockers from yesterday." },
          { type: "text", text: "Drafted rollout summary and next steps." },
        ],
        timestamp: Date.parse("2026-02-12T12:02:00.000Z"),
      },
    }),
  ];
  await fs.writeFile(sessionFile, `${lines.join("\n")}\n`, "utf8");
  return sessionFile;
}

async function createSharedState(tmpDir: string): Promise<string> {
  const sharedDir = path.join(tmpDir, "shared");
  const eventsDir = path.join(sharedDir, "events");
  await fs.mkdir(eventsDir, { recursive: true });

  await fs.writeFile(
    path.join(eventsDir, "priority-events.jsonl"),
    `${JSON.stringify({
      timestampUtc: "2026-02-12T11:50:00Z",
      priority: "Finish Telegram quality gate rollout",
    })}\n`,
    "utf8",
  );
  await fs.writeFile(
    path.join(eventsDir, "decision-events.jsonl"),
    `${JSON.stringify({
      timestampUtc: "2026-02-12T11:55:00Z",
      lane: "main",
      decision: "approve",
      reason: "ship deterministic cron path",
    })}\n`,
    "utf8",
  );
  await fs.writeFile(path.join(eventsDir, "signal-events.jsonl"), "", "utf8");
  await fs.writeFile(
    path.join(sharedDir, "TEAM_SYNC.md"),
    "# TEAM SYNC\n\n- backend: in_progress\n- content: idle\n",
    "utf8",
  );
  await fs.writeFile(
    path.join(sharedDir, "LEARNING_COMPOUND.md"),
    "# LEARNING COMPOUND\n\n- decision.approve: 2\n",
    "utf8",
  );

  return sharedDir;
}

describe("enqueueCompactionRehydrationForSession", () => {
  afterEach(() => {
    resetSystemEventsForTest();
  });

  it("does not enqueue when disabled", async () => {
    const queued = await enqueueCompactionRehydrationForSession({
      sessionKey: "main",
      enabledOverride: false,
    });
    expect(queued).toBe(false);
    expect(peekSystemEvents("main")).toEqual([]);
  });

  it("enqueues a continuity packet when enabled and data exists", async () => {
    const tmpDir = await fs.mkdtemp(path.join(os.tmpdir(), "openclaw-rehydrate-"));
    const sessionFile = await createSessionTranscriptFile(tmpDir);
    const sharedDir = await createSharedState(tmpDir);

    const queued = await enqueueCompactionRehydrationForSession({
      sessionKey: "main",
      sessionEntry: {
        sessionId: "sess-1",
        updatedAt: Date.now(),
        sessionFile,
      },
      sharedDir,
      enabledOverride: true,
      now: new Date("2026-02-12T12:10:00.000Z"),
      compactionCount: 3,
    });

    expect(queued).toBe(true);
    const events = peekSystemEvents("main");
    expect(events.length).toBe(1);
    expect(events[0]).toContain("COMPACTION_REHYDRATION_PACKET");
    expect(events[0]).toContain("recent.user_messages");
    expect(events[0]).toContain("recent.thinking_blocks");
    expect(events[0]).toContain("last24h.priority_events");
    expect(events[0]).toContain("Finish Telegram quality gate rollout");

    const recallRaw = await fs.readFile(path.join(sharedDir, "events", "recall-events.jsonl"), "utf8");
    expect(recallRaw).toContain('"eventType":"compaction_rehydration_enqueued"');
    expect(recallRaw).toContain('"sessionKey":"main"');
  });
});

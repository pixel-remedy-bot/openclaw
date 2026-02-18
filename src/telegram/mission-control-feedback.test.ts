import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, it } from "vitest";
import {
  appendMissionControlFeedbackEntry,
  parseMissionControlFeedbackFromCallback,
  parseMissionControlFeedbackFromText,
} from "./mission-control-feedback.js";

describe("parseMissionControlFeedbackFromCallback", () => {
  it("parses approve-like callbacks", () => {
    expect(parseMissionControlFeedbackFromCallback("Send Email")?.decision).toBe("send");
    expect(parseMissionControlFeedbackFromCallback("approve now")?.decision).toBe("approve");
    expect(parseMissionControlFeedbackFromCallback("approved_with_feedback")?.decision).toBe(
      "approved_with_feedback",
    );
  });

  it("parses reject/edit/next/skip callbacks", () => {
    expect(parseMissionControlFeedbackFromCallback("reject this")?.decision).toBe("reject");
    expect(parseMissionControlFeedbackFromCallback("Edit draft")?.decision).toBe("edit");
    expect(parseMissionControlFeedbackFromCallback("Next Deal")?.decision).toBe("next");
    expect(parseMissionControlFeedbackFromCallback("Skip")?.decision).toBe("skip");
  });

  it("ignores non-decision callback payloads", () => {
    expect(parseMissionControlFeedbackFromCallback("commands_page_2")).toBeNull();
    expect(parseMissionControlFeedbackFromCallback("mdl_sel_openai/gpt-5")).toBeNull();
    expect(parseMissionControlFeedbackFromCallback("status ping")).toBeNull();
  });

  it("appends feedback entries in expected format", async () => {
    const dir = await mkdtemp(join(tmpdir(), "mc-feedback-"));
    const feedbackFile = join(dir, "FEEDBACK_LOG.md");
    await appendMissionControlFeedbackEntry({
      lane: "main",
      decision: "approve",
      reason: "telegram_callback: approve",
      feedbackFile,
      now: new Date("2026-02-12T13:30:00.000Z"),
    });

    const raw = await readFile(feedbackFile, "utf8");
    expect(raw).toContain("# FEEDBACK LOG");
    expect(raw).toContain("[2026-02-12 13:30 UTC]");
    expect(raw).toContain("lane=main decision=approve");
    expect(raw).toContain('reason="telegram_callback: approve"');

    const eventRaw = await readFile(join(dir, "events", "decision-events.jsonl"), "utf8");
    expect(eventRaw).toContain('"eventType":"feedback_decision_logged"');
    expect(eventRaw).toContain('"lane":"main"');
    expect(eventRaw).toContain('"decision":"approve"');
  });
});

describe("parseMissionControlFeedbackFromText", () => {
  it("parses explicit feedback prefixes", () => {
    expect(parseMissionControlFeedbackFromText("/feedback approve this")?.decision).toBe("approve");
    expect(parseMissionControlFeedbackFromText("feedback reject this flow")?.decision).toBe(
      "reject",
    );
    expect(parseMissionControlFeedbackFromText("mc feedback edit hero section")?.decision).toBe(
      "edit",
    );
  });

  it("captures free-text rejection signals", () => {
    const parsed = parseMissionControlFeedbackFromText(
      "cofnalem zmiany, zla jakosc ux i nie trzyma stylu",
    );
    expect(parsed?.decision).toBe("reject");
    expect(parsed?.learning).toContain("zla jakosc");
  });

  it("ignores regular conversation", () => {
    expect(parseMissionControlFeedbackFromText("status ping")).toBeNull();
    expect(parseMissionControlFeedbackFromText("co dzisiaj robimy?")).toBeNull();
  });
});

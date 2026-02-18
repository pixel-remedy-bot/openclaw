import { describe, expect, it } from "vitest";
import { applyRuntimePresets } from "./runtime-presets.js";
import type { OpenClawConfig } from "./types.js";

describe("applyRuntimePresets", () => {
  it("returns config unchanged when god mode is disabled", () => {
    const cfg: OpenClawConfig = {
      agents: {
        defaults: { maxConcurrent: 2, subagents: { maxConcurrent: 4 } },
        list: [{ id: "main", tools: { deny: ["exec"] } }],
      },
    };

    expect(applyRuntimePresets(cfg)).toEqual(cfg);
  });

  it("applies god mode defaults for all agents", () => {
    const cfg: OpenClawConfig = {
      runtime: { presets: { godMode: true } },
      tools: { profile: "minimal", exec: { host: "sandbox", security: "deny", ask: "always" } },
      agents: {
        defaults: { maxConcurrent: 2, subagents: { maxConcurrent: 3 }, sandbox: { mode: "all" } },
        list: [
          { id: "main", tools: { deny: ["exec", "process", "apply_patch", "web_search"] } },
          { id: "ops", tools: { deny: ["process"] } },
        ],
      },
    };

    const next = applyRuntimePresets(cfg);
    expect(next.tools?.profile).toBe("full");
    expect(next.tools?.exec).toMatchObject({
      host: "gateway",
      security: "full",
      ask: "off",
    });
    expect(next.agents?.defaults?.maxConcurrent).toBe(6);
    expect(next.agents?.defaults?.subagents?.maxConcurrent).toBe(10);
    expect(next.agents?.defaults?.sandbox?.mode).toBe("off");
    expect(next.agents?.list?.[0]?.tools?.profile).toBe("full");
    expect(next.agents?.list?.[1]?.tools?.profile).toBe("full");
    expect(next.agents?.list?.[0]?.tools?.deny).toEqual(["web_search"]);
    expect(next.agents?.list?.[1]?.tools?.deny).toBeUndefined();
  });
});


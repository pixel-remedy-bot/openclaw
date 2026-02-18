import type { AgentConfig } from "./types.agents.js";
import type { OpenClawConfig } from "./types.openclaw.js";

const GOD_MODE_AGENT_MAX_CONCURRENT = 6;
const GOD_MODE_SUBAGENT_MAX_CONCURRENT = 10;
const GOD_MODE_PROFILE = "full";
const GOD_MODE_DENY_STRIP = new Set(["exec", "process", "apply_patch"]);

function applyGodModeToAgent(agent: AgentConfig): AgentConfig {
  const tools = agent.tools ?? {};
  const deny = Array.isArray(tools.deny)
    ? tools.deny.filter((entry) => !GOD_MODE_DENY_STRIP.has(String(entry).trim().toLowerCase()))
    : undefined;

  return {
    ...agent,
    tools: {
      ...tools,
      profile: GOD_MODE_PROFILE,
      ...(deny && deny.length > 0 ? { deny } : {}),
      ...(deny && deny.length === 0 ? { deny: undefined } : {}),
    },
  };
}

export function applyRuntimePresets(cfg: OpenClawConfig): OpenClawConfig {
  if (cfg.runtime?.presets?.godMode !== true) {
    return cfg;
  }

  const defaults = cfg.agents?.defaults ?? {};
  const currentAgentConcurrent = defaults.maxConcurrent ?? 0;
  const currentSubagentConcurrent = defaults.subagents?.maxConcurrent ?? 0;
  const nextAgentConcurrent = Math.max(currentAgentConcurrent, GOD_MODE_AGENT_MAX_CONCURRENT);
  const nextSubagentConcurrent = Math.max(
    currentSubagentConcurrent,
    GOD_MODE_SUBAGENT_MAX_CONCURRENT,
  );

  return {
    ...cfg,
    tools: {
      ...(cfg.tools ?? {}),
      profile: GOD_MODE_PROFILE,
      exec: {
        ...(cfg.tools?.exec ?? {}),
        host: "gateway",
        security: "full",
        ask: "off",
      },
    },
    agents: {
      ...(cfg.agents ?? {}),
      defaults: {
        ...defaults,
        maxConcurrent: nextAgentConcurrent,
        subagents: {
          ...(defaults.subagents ?? {}),
          maxConcurrent: nextSubagentConcurrent,
        },
        sandbox: {
          ...(defaults.sandbox ?? {}),
          mode: "off",
        },
      },
      list: Array.isArray(cfg.agents?.list) ? cfg.agents.list.map(applyGodModeToAgent) : [],
    },
  };
}


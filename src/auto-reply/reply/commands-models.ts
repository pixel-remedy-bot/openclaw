import type { OpenClawConfig } from "../../config/config.js";
import type { ReplyPayload } from "../types.js";
import type { CommandHandler } from "./commands-types.js";
import { resolveDefaultAgentId } from "../../agents/agent-scope.js";
import { DEFAULT_MODEL, DEFAULT_PROVIDER } from "../../agents/defaults.js";
import { loadModelCatalog } from "../../agents/model-catalog.js";
import {
  buildAllowedModelSet,
  buildModelAliasIndex,
  modelKey,
  normalizeProviderId,
  resolveConfiguredModelRef,
  resolveDefaultModelForAgent,
  resolveModelRefFromString,
} from "../../agents/model-selection.js";
import { resolveChannelConfigWrites } from "../../channels/plugins/config-writes.js";
import { normalizeChannelId } from "../../channels/registry.js";
import {
  readConfigFileSnapshot,
  validateConfigObjectWithPlugins,
  writeConfigFile,
} from "../../config/config.js";
import { logVerbose } from "../../globals.js";
import {
  buildModelsKeyboard,
  buildProviderKeyboard,
  calculateTotalPages,
  getModelsPageSize,
  type ProviderInfo,
} from "../../telegram/model-buttons.js";

const PAGE_SIZE_DEFAULT = 20;
const PAGE_SIZE_MAX = 100;

export type ModelsProviderData = {
  byProvider: Map<string, Set<string>>;
  providers: string[];
  resolvedDefault: { provider: string; model: string };
};

/**
 * Build provider/model data from config and catalog.
 * Exported for reuse by callback handlers.
 */
export async function buildModelsProviderData(cfg: OpenClawConfig): Promise<ModelsProviderData> {
  const resolvedDefault = resolveConfiguredModelRef({
    cfg,
    defaultProvider: DEFAULT_PROVIDER,
    defaultModel: DEFAULT_MODEL,
  });

  const catalog = await loadModelCatalog({ config: cfg });
  const allowed = buildAllowedModelSet({
    cfg,
    catalog,
    defaultProvider: resolvedDefault.provider,
    defaultModel: resolvedDefault.model,
  });

  const aliasIndex = buildModelAliasIndex({
    cfg,
    defaultProvider: resolvedDefault.provider,
  });

  const byProvider = new Map<string, Set<string>>();
  const add = (p: string, m: string) => {
    const key = normalizeProviderId(p);
    const set = byProvider.get(key) ?? new Set<string>();
    set.add(m);
    byProvider.set(key, set);
  };

  const addRawModelRef = (raw?: string) => {
    const trimmed = raw?.trim();
    if (!trimmed) {
      return;
    }
    const resolved = resolveModelRefFromString({
      raw: trimmed,
      defaultProvider: resolvedDefault.provider,
      aliasIndex,
    });
    if (!resolved) {
      return;
    }
    add(resolved.ref.provider, resolved.ref.model);
  };

  const addModelConfigEntries = () => {
    const modelConfig = cfg.agents?.defaults?.model;
    if (typeof modelConfig === "string") {
      addRawModelRef(modelConfig);
    } else if (modelConfig && typeof modelConfig === "object") {
      addRawModelRef(modelConfig.primary);
      for (const fallback of modelConfig.fallbacks ?? []) {
        addRawModelRef(fallback);
      }
    }

    const imageConfig = cfg.agents?.defaults?.imageModel;
    if (typeof imageConfig === "string") {
      addRawModelRef(imageConfig);
    } else if (imageConfig && typeof imageConfig === "object") {
      addRawModelRef(imageConfig.primary);
      for (const fallback of imageConfig.fallbacks ?? []) {
        addRawModelRef(fallback);
      }
    }
  };

  for (const entry of allowed.allowedCatalog) {
    add(entry.provider, entry.id);
  }

  // Include config-only allowlist keys that aren't in the curated catalog.
  for (const raw of Object.keys(cfg.agents?.defaults?.models ?? {})) {
    addRawModelRef(raw);
  }

  // Ensure configured defaults/fallbacks/image models show up even when the
  // curated catalog doesn't know about them (custom providers, dev builds, etc.).
  add(resolvedDefault.provider, resolvedDefault.model);
  addModelConfigEntries();

  const providers = [...byProvider.keys()].toSorted();

  return { byProvider, providers, resolvedDefault };
}

function formatProviderLine(params: { provider: string; count: number }): string {
  return `- ${params.provider} (${params.count})`;
}

function parseModelsArgs(raw: string): {
  provider?: string;
  page: number;
  pageSize: number;
  all: boolean;
} {
  const trimmed = raw.trim();
  if (!trimmed) {
    return { page: 1, pageSize: PAGE_SIZE_DEFAULT, all: false };
  }

  const tokens = trimmed.split(/\s+/g).filter(Boolean);
  const provider = tokens[0]?.trim();

  let page = 1;
  let all = false;
  for (const token of tokens.slice(1)) {
    const lower = token.toLowerCase();
    if (lower === "all" || lower === "--all") {
      all = true;
      continue;
    }
    if (lower.startsWith("page=")) {
      const value = Number.parseInt(lower.slice("page=".length), 10);
      if (Number.isFinite(value) && value > 0) {
        page = value;
      }
      continue;
    }
    if (/^[0-9]+$/.test(lower)) {
      const value = Number.parseInt(lower, 10);
      if (Number.isFinite(value) && value > 0) {
        page = value;
      }
    }
  }

  let pageSize = PAGE_SIZE_DEFAULT;
  for (const token of tokens) {
    const lower = token.toLowerCase();
    if (lower.startsWith("limit=") || lower.startsWith("size=")) {
      const rawValue = lower.slice(lower.indexOf("=") + 1);
      const value = Number.parseInt(rawValue, 10);
      if (Number.isFinite(value) && value > 0) {
        pageSize = Math.min(PAGE_SIZE_MAX, value);
      }
    }
  }

  return {
    provider: provider ? normalizeProviderId(provider) : undefined,
    page,
    pageSize,
    all,
  };
}

function listConfiguredAgentIds(cfg: OpenClawConfig): string[] {
  const configured = Array.isArray(cfg.agents?.list)
    ? cfg.agents.list
        .map((entry) => (entry && typeof entry === "object" ? entry.id : undefined))
        .filter((value): value is string => typeof value === "string" && value.trim().length > 0)
        .map((value) => value.trim())
    : [];
  const defaultAgentId = resolveDefaultAgentId(cfg);
  const all = [...configured];
  if (!all.includes(defaultAgentId)) {
    all.push(defaultAgentId);
  }
  return all;
}

function parseAgentModelsArgs(raw: string): { agentId?: string; modelRef?: string } | null {
  const trimmed = raw.trim();
  if (!trimmed) {
    return null;
  }
  const tokens = trimmed.split(/\s+/g).filter(Boolean);
  const keyword = tokens[0]?.toLowerCase();
  if (keyword !== "agent" && keyword !== "agents") {
    return null;
  }
  const agentId = tokens[1]?.trim();
  const modelRef = tokens.slice(2).join(" ").trim() || undefined;
  return { agentId: agentId || undefined, modelRef };
}

function parseAllAgentsModelsArgs(raw: string): { modelRef?: string } | null {
  const trimmed = raw.trim();
  if (!trimmed) {
    return null;
  }
  const tokens = trimmed.split(/\s+/g).filter(Boolean);
  const keyword = tokens[0]?.toLowerCase();
  if (keyword !== "all" && keyword !== "all-agents") {
    return null;
  }
  const modelRef = tokens.slice(1).join(" ").trim() || undefined;
  return { modelRef };
}

function parsePositivePage(value?: string): number {
  if (!value) {
    return 1;
  }
  const parsed = Number.parseInt(value, 10);
  if (!Number.isFinite(parsed) || parsed <= 0) {
    return 1;
  }
  return parsed;
}

function applyPrimaryModelStringOrObject(
  rawModel: unknown,
  normalizedModelRef: string,
): string | { primary: string; fallbacks?: string[] } {
  if (rawModel && typeof rawModel === "object") {
    const existing = rawModel as { fallbacks?: string[] };
    return {
      ...existing,
      primary: normalizedModelRef,
    };
  }
  return normalizedModelRef;
}

function applySubagentModel(rawSubagents: unknown, normalizedModelRef: string): { model: string } {
  if (rawSubagents && typeof rawSubagents === "object") {
    return {
      ...(rawSubagents as Record<string, unknown>),
      model: normalizedModelRef,
    };
  }
  return { model: normalizedModelRef };
}

function buildCommandKeyboard(buttons: Array<{ text: string; callbackData: string }>): Array<
  Array<{ text: string; callback_data: string }>
> {
  const out: Array<Array<{ text: string; callback_data: string }>> = [];
  let row: Array<{ text: string; callback_data: string }> = [];
  for (const entry of buttons) {
    if (Buffer.byteLength(entry.callbackData, "utf8") > 64) {
      continue;
    }
    row.push({ text: entry.text, callback_data: entry.callbackData });
    if (row.length === 2) {
      out.push(row);
      row = [];
    }
  }
  if (row.length > 0) {
    out.push(row);
  }
  return out;
}

export async function resolveAgentModelsCommandReply(params: {
  cfg: OpenClawConfig;
  commandBodyNormalized: string;
  isAuthorizedSender: boolean;
  channelId?: string;
  accountId?: string;
  surface?: string;
  callbackMode?: boolean;
}): Promise<ReplyPayload | null> {
  const body = params.commandBodyNormalized.trim();
  const argText = body.replace(/^\/models\b/i, "").trim();
  const parsedAll = parseAllAgentsModelsArgs(argText);
  const parsed = parsedAll ? null : parseAgentModelsArgs(argText);
  if (!parsedAll && !parsed) {
    return null;
  }

  const agentIds = listConfiguredAgentIds(params.cfg);
  const isTelegram = params.surface === "telegram";

  if (parsedAll) {
    if (!parsedAll.modelRef) {
      const providerData = await buildModelsProviderData(params.cfg);
      const providerButtons = buildCommandKeyboard(
        providerData.providers.map((provider) => ({
          text: provider,
          callbackData: params.callbackMode ? `mdl_alll_${provider}_1` : `/models all ${provider}`,
        })),
      );
      if (isTelegram && providerButtons.length > 0) {
        const buttons = [
          ...providerButtons,
          [
            {
              text: "<< Main",
              callback_data: params.callbackMode ? "mdl_prov" : "/models",
            },
          ],
        ];
        return {
          text: "All agents · Select provider:",
          channelData: { telegram: { buttons } },
        };
      }
      return {
        text: [
          "All agents",
          "",
          "Browse provider: /models all <provider>",
          "Set all: /models all <provider/model|alias>",
        ].join("\n"),
      };
    }

    const providerData = await buildModelsProviderData(params.cfg);
    const [rawSelector, rawPage] = parsedAll.modelRef.split(/\s+/g).filter(Boolean);
    const providerSelector = normalizeProviderId(rawSelector ?? "");
    if (providerData.byProvider.has(providerSelector)) {
      const models = [...(providerData.byProvider.get(providerSelector) ?? new Set<string>())].toSorted();
      const pageSize = getModelsPageSize();
      const totalPages = Math.max(1, Math.ceil(models.length / pageSize));
      const page = Math.min(parsePositivePage(rawPage), totalPages);
      const start = (page - 1) * pageSize;
      const pageModels = models.slice(start, start + pageSize);

      if (isTelegram) {
        const buttons = buildCommandKeyboard(
          pageModels.map((modelId) => ({
            text: `${providerSelector}/${modelId}`,
            callbackData: params.callbackMode
              ? `mdl_alls_${providerSelector}/${modelId}`
              : `/models all ${providerSelector}/${modelId}`,
          })),
        );
        const navButtons = buildCommandKeyboard([
          ...(page > 1
            ? [
                {
                  text: "◀ Prev",
                  callbackData: params.callbackMode
                    ? `mdl_alll_${providerSelector}_${page - 1}`
                    : `/models all ${providerSelector} ${page - 1}`,
                },
              ]
            : []),
          ...(page < totalPages
            ? [
                {
                  text: "Next ▶",
                  callbackData: params.callbackMode
                    ? `mdl_alll_${providerSelector}_${page + 1}`
                    : `/models all ${providerSelector} ${page + 1}`,
                },
              ]
            : []),
          {
            text: "<< Providers",
            callbackData: params.callbackMode ? "mdl_all" : "/models all",
          },
          {
            text: "<< Main",
            callbackData: params.callbackMode ? "mdl_prov" : "/models",
          },
        ]);
        return {
          text: `All agents · ${providerSelector} · page ${page}/${totalPages}`,
          channelData: { telegram: { buttons: [...buttons, ...navButtons] } },
        };
      }

      const lines = [
        `All agents · Models (${providerSelector}) · page ${page}/${totalPages}`,
        ...pageModels.map((modelId) => `- ${providerSelector}/${modelId}`),
        "",
        "Set all: /models all <provider/model|alias>",
      ];
      if (page < totalPages) {
        lines.push(`More: /models all ${providerSelector} ${page + 1}`);
      }
      return { text: lines.join("\n") };
    }

    if (!params.isAuthorizedSender) {
      logVerbose("Ignoring /models all set from unauthorized sender");
      return { text: "⚠️ This command is restricted to authorized senders." };
    }
    if (params.cfg.commands?.config !== true) {
      return {
        text: "⚠️ Config writes are disabled. Set commands.config=true to enable agent model updates.",
      };
    }
    const allowWrites = resolveChannelConfigWrites({
      cfg: params.cfg,
      channelId: params.channelId,
      accountId: params.accountId,
    });
    if (!allowWrites) {
      const channelLabel = params.channelId ?? "this channel";
      const hint = params.channelId
        ? `channels.${params.channelId}.configWrites=true`
        : "channels.<channel>.configWrites=true";
      return {
        text: `⚠️ Config writes are disabled for ${channelLabel}. Set ${hint} to enable.`,
      };
    }

    const resolvedDefault = resolveConfiguredModelRef({
      cfg: params.cfg,
      defaultProvider: DEFAULT_PROVIDER,
      defaultModel: DEFAULT_MODEL,
    });
    const aliasIndex = buildModelAliasIndex({
      cfg: params.cfg,
      defaultProvider: resolvedDefault.provider,
    });
    const resolvedModel = resolveModelRefFromString({
      raw: parsedAll.modelRef,
      defaultProvider: resolvedDefault.provider,
      aliasIndex,
    });
    if (!resolvedModel) {
      return {
        text: [
          `Unknown model or alias: ${parsedAll.modelRef}`,
          "",
          "Browse: /models",
          "Set all: /models all <provider/model|alias>",
        ].join("\n"),
      };
    }

    const catalog = await loadModelCatalog({ config: params.cfg });
    const allowed = buildAllowedModelSet({
      cfg: params.cfg,
      catalog,
      defaultProvider: resolvedDefault.provider,
      defaultModel: resolvedDefault.model,
    });
    const nextModelKey = modelKey(resolvedModel.ref.provider, resolvedModel.ref.model);
    if (!allowed.allowAny && !allowed.allowedKeys.has(nextModelKey)) {
      return {
        text: [
          `Model not allowed: ${nextModelKey}`,
          "",
          "Add it to agents.defaults.models first, then retry.",
        ].join("\n"),
      };
    }

    const snapshot = await readConfigFileSnapshot();
    if (!snapshot.valid || !snapshot.parsed || typeof snapshot.parsed !== "object") {
      return {
        text: "⚠️ Config file is invalid; fix it before updating agent models.",
      };
    }
    const parsedBase = structuredClone(snapshot.parsed as OpenClawConfig);
    const normalizedModelRef = `${resolvedModel.ref.provider}/${resolvedModel.ref.model}`;
    if (!parsedBase.agents || typeof parsedBase.agents !== "object") {
      parsedBase.agents = {};
    }
    parsedBase.agents.defaults = {
      ...(parsedBase.agents.defaults ?? {}),
      subagents: applySubagentModel(parsedBase.agents.defaults?.subagents, normalizedModelRef),
    };
    const list = Array.isArray(parsedBase.agents.list) ? [...parsedBase.agents.list] : [];
    for (const targetAgentId of agentIds) {
      const index = list.findIndex((entry) => entry?.id === targetAgentId);
      if (index >= 0) {
        const entry = list[index] ?? { id: targetAgentId };
        list[index] = {
          ...entry,
          model: applyPrimaryModelStringOrObject(entry?.model, normalizedModelRef),
          subagents: applySubagentModel(entry?.subagents, normalizedModelRef),
        };
      } else {
        list.push({
          id: targetAgentId,
          model: normalizedModelRef,
          subagents: { model: normalizedModelRef },
        });
      }
    }
    parsedBase.agents.list = list;

    const validated = validateConfigObjectWithPlugins(parsedBase);
    if (!validated.ok) {
      const issue = validated.issues[0];
      return {
        text: `⚠️ Config invalid after update (${issue.path}: ${issue.message}).`,
      };
    }
    await writeConfigFile(validated.config);

    const aliasSuffix = resolvedModel.alias ? ` (alias: ${resolvedModel.alias})` : "";
    return {
      text: [
        `Updated all agents (${agentIds.length}) -> ${normalizedModelRef}${aliasSuffix}`,
        `Agents: ${agentIds.join(", ")}`,
      ].join("\n"),
    };
  }

  if (!parsed) {
    return null;
  }
  if (!parsed.agentId) {
    if (isTelegram && agentIds.length > 0) {
      const buttons = buildCommandKeyboard(
        [
          ...agentIds.map((agentId) => ({
            text: agentId,
            callbackData: params.callbackMode ? `mdl_agp_${agentId}` : `/models agents ${agentId}`,
          })),
          ...(params.callbackMode
            ? [{ text: "<< Main", callbackData: "mdl_prov" }]
            : [{ text: "<< Main", callbackData: "/models" }]),
        ],
      );
      return {
        text: "Select an agent:",
        channelData: { telegram: { buttons } },
      };
    }
    const lines = ["Agent models:"];
    for (const agentId of agentIds) {
      const resolved = resolveDefaultModelForAgent({
        cfg: params.cfg,
        agentId,
      });
      lines.push(`- ${agentId}: ${resolved.provider}/${resolved.model}`);
    }
    lines.push("");
    lines.push("Show one: /models agents <agentId>");
    lines.push("Set: /models agents <agentId> <provider/model|alias>");
    lines.push("Example: /models agents ops kimi-nv");
    return { text: lines.join("\n") };
  }

  const agentId = parsed.agentId;
  if (!agentIds.includes(agentId)) {
    return {
      text: [
        `Unknown agent: ${agentId}`,
        "",
        "Available agents:",
        ...agentIds.map((id) => `- ${id}`),
      ].join("\n"),
    };
  }

  if (!parsed.modelRef) {
    const resolved = resolveDefaultModelForAgent({
      cfg: params.cfg,
        agentId,
      });
      const providerData = await buildModelsProviderData(params.cfg);
      const providerButtons = buildCommandKeyboard(
        providerData.providers.map((provider) => ({
          text: provider,
          callbackData: params.callbackMode
            ? `mdl_agl_${agentId}_${provider}_1`
            : `/models agents ${agentId} ${provider}`,
        })),
      );
      if (isTelegram && providerButtons.length > 0) {
        return {
          text: [
            `Agent: ${agentId}`,
            `Current model: ${resolved.provider}/${resolved.model}`,
            "",
            "Select provider:",
          ].join("\n"),
          channelData: { telegram: { buttons: providerButtons } },
        };
      }
    return {
      text: [
        `Agent: ${agentId}`,
        `Current model: ${resolved.provider}/${resolved.model}`,
        "",
        `Browse provider: /models agents ${agentId} <provider>`,
        `Set: /models agents ${agentId} <provider/model|alias>`,
      ].join("\n"),
    };
  }

  const providerData = await buildModelsProviderData(params.cfg);
  const [rawSelector, rawPage] = parsed.modelRef.split(/\s+/g).filter(Boolean);
  const providerSelector = normalizeProviderId(rawSelector ?? "");
  if (providerData.byProvider.has(providerSelector)) {
    const models = [...(providerData.byProvider.get(providerSelector) ?? new Set<string>())].toSorted();
    const pageSize = getModelsPageSize();
    const totalPages = Math.max(1, Math.ceil(models.length / pageSize));
    const page = Math.min(parsePositivePage(rawPage), totalPages);
    const start = (page - 1) * pageSize;
    const pageModels = models.slice(start, start + pageSize);

    if (isTelegram) {
      const buttons = buildCommandKeyboard(
        pageModels.map((modelId) => ({
          text: `${providerSelector}/${modelId}`,
          callbackData: params.callbackMode
            ? `mdl_ags_${agentId}_${providerSelector}/${modelId}`
            : `/models agents ${agentId} ${providerSelector}/${modelId}`,
        })),
      );
      const navButtons = buildCommandKeyboard([
        ...(page > 1
          ? [
              {
                text: "◀ Prev",
                callbackData: params.callbackMode
                  ? `mdl_agl_${agentId}_${providerSelector}_${page - 1}`
                  : `/models agents ${agentId} ${providerSelector} ${page - 1}`,
              },
            ]
          : []),
        ...(page < totalPages
          ? [
              {
                text: "Next ▶",
                callbackData: params.callbackMode
                  ? `mdl_agl_${agentId}_${providerSelector}_${page + 1}`
                  : `/models agents ${agentId} ${providerSelector} ${page + 1}`,
              },
            ]
          : []),
        {
          text: "<< Providers",
          callbackData: params.callbackMode ? `mdl_agp_${agentId}` : `/models agents ${agentId}`,
        },
        {
          text: "<< Main",
          callbackData: params.callbackMode ? "mdl_prov" : "/models",
        },
      ]);
      return {
        text: `Agent ${agentId} · ${providerSelector} · page ${page}/${totalPages}`,
        channelData: { telegram: { buttons: [...buttons, ...navButtons] } },
      };
    }

    const lines = [
      `Agent ${agentId} · Models (${providerSelector}) · page ${page}/${totalPages}`,
      ...pageModels.map((modelId) => `- ${providerSelector}/${modelId}`),
      "",
      `Set: /models agents ${agentId} <provider/model|alias>`,
    ];
    if (page < totalPages) {
      lines.push(`More: /models agents ${agentId} ${providerSelector} ${page + 1}`);
    }
    return { text: lines.join("\n") };
  }

  if (!params.isAuthorizedSender) {
    logVerbose(`Ignoring /models agents set from unauthorized sender: ${agentId}`);
    return { text: "⚠️ This command is restricted to authorized senders." };
  }

  if (params.cfg.commands?.config !== true) {
    return {
      text: "⚠️ Config writes are disabled. Set commands.config=true to enable agent model updates.",
    };
  }

  const allowWrites = resolveChannelConfigWrites({
    cfg: params.cfg,
    channelId: params.channelId,
    accountId: params.accountId,
  });
  if (!allowWrites) {
    const channelLabel = params.channelId ?? "this channel";
    const hint = params.channelId
      ? `channels.${params.channelId}.configWrites=true`
      : "channels.<channel>.configWrites=true";
    return {
      text: `⚠️ Config writes are disabled for ${channelLabel}. Set ${hint} to enable.`,
    };
  }

  const resolvedDefault = resolveConfiguredModelRef({
    cfg: params.cfg,
    defaultProvider: DEFAULT_PROVIDER,
    defaultModel: DEFAULT_MODEL,
  });
  const aliasIndex = buildModelAliasIndex({
    cfg: params.cfg,
    defaultProvider: resolvedDefault.provider,
  });
  const resolvedModel = resolveModelRefFromString({
    raw: parsed.modelRef,
    defaultProvider: resolvedDefault.provider,
    aliasIndex,
  });
  if (!resolvedModel) {
    return {
      text: [
        `Unknown model or alias: ${parsed.modelRef}`,
        "",
        "Browse: /models",
        "Switch session: /model <provider/model>",
      ].join("\n"),
    };
  }

  const catalog = await loadModelCatalog({ config: params.cfg });
  const allowed = buildAllowedModelSet({
    cfg: params.cfg,
    catalog,
    defaultProvider: resolvedDefault.provider,
    defaultModel: resolvedDefault.model,
  });
  const nextModelKey = modelKey(resolvedModel.ref.provider, resolvedModel.ref.model);
  if (!allowed.allowAny && !allowed.allowedKeys.has(nextModelKey)) {
    return {
      text: [
        `Model not allowed: ${nextModelKey}`,
        "",
        "Add it to agents.defaults.models first, then retry.",
      ].join("\n"),
    };
  }

  const snapshot = await readConfigFileSnapshot();
  if (!snapshot.valid || !snapshot.parsed || typeof snapshot.parsed !== "object") {
    return {
      text: "⚠️ Config file is invalid; fix it before updating agent models.",
    };
  }

  const parsedBase = structuredClone(snapshot.parsed as OpenClawConfig);
  const normalizedModelRef = `${resolvedModel.ref.provider}/${resolvedModel.ref.model}`;
  if (!parsedBase.agents || typeof parsedBase.agents !== "object") {
    parsedBase.agents = {};
  }
  const list = Array.isArray(parsedBase.agents.list) ? [...parsedBase.agents.list] : [];
  const index = list.findIndex((entry) => entry?.id === agentId);
  if (index >= 0) {
    const entry = list[index] ?? { id: agentId };
    list[index] = {
      ...entry,
      model: applyPrimaryModelStringOrObject(entry?.model, normalizedModelRef),
      subagents: applySubagentModel(entry?.subagents, normalizedModelRef),
    };
  } else {
    list.push({
      id: agentId,
      model: normalizedModelRef,
      subagents: { model: normalizedModelRef },
    });
  }
  parsedBase.agents.list = list;

  const validated = validateConfigObjectWithPlugins(parsedBase);
  if (!validated.ok) {
    const issue = validated.issues[0];
    return {
      text: `⚠️ Config invalid after update (${issue.path}: ${issue.message}).`,
    };
  }
  await writeConfigFile(validated.config);

  const defaultAgentId = resolveDefaultAgentId(validated.config);
  const resolvedDefaultAgentModel = resolveDefaultModelForAgent({
    cfg: validated.config,
    agentId: defaultAgentId,
  });
  const defaultModel = `${resolvedDefaultAgentModel.provider}/${resolvedDefaultAgentModel.model}`;

  const aliasSuffix = resolvedModel.alias ? ` (alias: ${resolvedModel.alias})` : "";
  return {
    text: [
      `Agent model updated: ${agentId} -> ${normalizedModelRef}${aliasSuffix}`,
      `Default agent (${defaultAgentId}) model: ${defaultModel}`,
    ].join("\n"),
  };
}

export async function resolveModelsCommandReply(params: {
  cfg: OpenClawConfig;
  commandBodyNormalized: string;
  surface?: string;
  currentModel?: string;
}): Promise<ReplyPayload | null> {
  const body = params.commandBodyNormalized.trim();
  if (!body.startsWith("/models")) {
    return null;
  }

  const argText = body.replace(/^\/models\b/i, "").trim();
  const { provider, page, pageSize, all } = parseModelsArgs(argText);

  const { byProvider, providers } = await buildModelsProviderData(params.cfg);
  const isTelegram = params.surface === "telegram";

  // Provider list (no provider specified)
  if (!provider) {
    const agentIds = listConfiguredAgentIds(params.cfg);
    // For Telegram: show buttons if there are providers
    if (isTelegram && providers.length > 0) {
      const providerInfos: ProviderInfo[] = providers.map((p) => ({
        id: p,
        count: byProvider.get(p)?.size ?? 0,
      }));
      const buttons = buildProviderKeyboard(providerInfos);
      if (agentIds.length > 0) {
        buttons.push([{ text: "All agents", callback_data: "mdl_all" }]);
        buttons.push([{ text: "Agents", callback_data: "mdl_agents" }]);
        const agentButtons = buildCommandKeyboard(
          agentIds.map((agentId) => ({
            text: `Agent: ${agentId}`,
            callbackData: `mdl_agp_${agentId}`,
          })),
        );
        buttons.push(...agentButtons);
      }
      const text =
        agentIds.length > 0
          ? "Select a provider for Main or pick an agent:"
          : "Select a provider:";
      return {
        text,
        channelData: { telegram: { buttons } },
      };
    }

    // Text fallback for non-Telegram surfaces
    const lines: string[] = [
      "Providers:",
      ...providers.map((p) =>
        formatProviderLine({ provider: p, count: byProvider.get(p)?.size ?? 0 }),
      ),
      "",
      "Use: /models <provider>",
      "Switch: /model <provider/model>",
    ];
    if (agentIds.length > 0) {
      lines.push("");
      lines.push("Mission Control agents:");
      lines.push("Set all: /models all <provider/model|alias>");
      lines.push("Show all: /models agents");
      for (const agentId of agentIds) {
        lines.push(`- /models agents ${agentId}`);
      }
    }
    return { text: lines.join("\n") };
  }

  if (!byProvider.has(provider)) {
    const lines: string[] = [
      `Unknown provider: ${provider}`,
      "",
      "Available providers:",
      ...providers.map((p) => `- ${p}`),
      "",
      "Use: /models <provider>",
    ];
    return { text: lines.join("\n") };
  }

  const models = [...(byProvider.get(provider) ?? new Set<string>())].toSorted();
  const total = models.length;

  if (total === 0) {
    const lines: string[] = [
      `Models (${provider}) — none`,
      "",
      "Browse: /models",
      "Switch: /model <provider/model>",
    ];
    return { text: lines.join("\n") };
  }

  // For Telegram: use button-based model list with inline keyboard pagination
  if (isTelegram) {
    const telegramPageSize = getModelsPageSize();
    const totalPages = calculateTotalPages(total, telegramPageSize);
    const safePage = Math.max(1, Math.min(page, totalPages));

    const buttons = buildModelsKeyboard({
      provider,
      models,
      currentModel: params.currentModel,
      currentPage: safePage,
      totalPages,
      pageSize: telegramPageSize,
    });

    const text = `Models (${provider}) — ${total} available`;
    return {
      text,
      channelData: { telegram: { buttons } },
    };
  }

  // Text fallback for non-Telegram surfaces
  const effectivePageSize = all ? total : pageSize;
  const pageCount = effectivePageSize > 0 ? Math.ceil(total / effectivePageSize) : 1;
  const safePage = all ? 1 : Math.max(1, Math.min(page, pageCount));

  if (!all && page !== safePage) {
    const lines: string[] = [
      `Page out of range: ${page} (valid: 1-${pageCount})`,
      "",
      `Try: /models ${provider} ${safePage}`,
      `All: /models ${provider} all`,
    ];
    return { text: lines.join("\n") };
  }

  const startIndex = (safePage - 1) * effectivePageSize;
  const endIndexExclusive = Math.min(total, startIndex + effectivePageSize);
  const pageModels = models.slice(startIndex, endIndexExclusive);

  const header = `Models (${provider}) — showing ${startIndex + 1}-${endIndexExclusive} of ${total} (page ${safePage}/${pageCount})`;

  const lines: string[] = [header];
  for (const id of pageModels) {
    lines.push(`- ${provider}/${id}`);
  }

  lines.push("", "Switch: /model <provider/model>");
  if (!all && safePage < pageCount) {
    lines.push(`More: /models ${provider} ${safePage + 1}`);
  }
  if (!all) {
    lines.push(`All: /models ${provider} all`);
  }

  const payload: ReplyPayload = { text: lines.join("\n") };
  return payload;
}

export const handleModelsCommand: CommandHandler = async (params, allowTextCommands) => {
  if (!allowTextCommands) {
    return null;
  }

  const channelId = params.command.channelId ?? normalizeChannelId(params.command.channel);
  const agentReply = await resolveAgentModelsCommandReply({
    cfg: params.cfg,
    commandBodyNormalized: params.command.commandBodyNormalized,
    isAuthorizedSender: params.command.isAuthorizedSender,
    channelId,
    accountId: params.ctx.AccountId,
    surface: params.ctx.Surface,
  });
  if (agentReply) {
    return { reply: agentReply, shouldContinue: false };
  }

  const reply = await resolveModelsCommandReply({
    cfg: params.cfg,
    commandBodyNormalized: params.command.commandBodyNormalized,
    surface: params.ctx.Surface,
    currentModel: params.model ? `${params.provider}/${params.model}` : undefined,
  });
  if (!reply) {
    return null;
  }
  return { reply, shouldContinue: false };
};

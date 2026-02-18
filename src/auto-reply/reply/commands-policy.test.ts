import { describe, expect, it, vi } from "vitest";
import type { OpenClawConfig } from "../../config/config.js";
import type { MsgContext } from "../templating.js";
import { buildCommandContext, handleCommands } from "./commands.js";
import { parseInlineDirectives } from "./directive-handling.js";

const readConfigFileSnapshotMock = vi.hoisted(() => vi.fn());
const validateConfigObjectWithPluginsMock = vi.hoisted(() => vi.fn());
const writeConfigFileMock = vi.hoisted(() => vi.fn());

vi.mock("../../config/config.js", async () => {
  const actual =
    await vi.importActual<typeof import("../../config/config.js")>("../../config/config.js");
  return {
    ...actual,
    readConfigFileSnapshot: readConfigFileSnapshotMock,
    validateConfigObjectWithPlugins: validateConfigObjectWithPluginsMock,
    writeConfigFile: writeConfigFileMock,
  };
});

const readChannelAllowFromStoreMock = vi.hoisted(() => vi.fn());
const addChannelAllowFromStoreEntryMock = vi.hoisted(() => vi.fn());
const removeChannelAllowFromStoreEntryMock = vi.hoisted(() => vi.fn());

vi.mock("../../pairing/pairing-store.js", async () => {
  const actual = await vi.importActual<typeof import("../../pairing/pairing-store.js")>(
    "../../pairing/pairing-store.js",
  );
  return {
    ...actual,
    readChannelAllowFromStore: readChannelAllowFromStoreMock,
    addChannelAllowFromStoreEntry: addChannelAllowFromStoreEntryMock,
    removeChannelAllowFromStoreEntry: removeChannelAllowFromStoreEntryMock,
  };
});

vi.mock("../../channels/plugins/pairing.js", async () => {
  const actual = await vi.importActual<typeof import("../../channels/plugins/pairing.js")>(
    "../../channels/plugins/pairing.js",
  );
  return {
    ...actual,
    listPairingChannels: () => ["telegram"],
  };
});

vi.mock("../../agents/model-catalog.js", () => ({
  loadModelCatalog: vi.fn(async () => [
    { provider: "anthropic", id: "claude-opus-4-5", name: "Claude Opus" },
    { provider: "anthropic", id: "claude-sonnet-4-5", name: "Claude Sonnet" },
    { provider: "openai", id: "gpt-4.1", name: "GPT-4.1" },
    { provider: "openai", id: "gpt-4.1-mini", name: "GPT-4.1 Mini" },
    { provider: "google", id: "gemini-2.0-flash", name: "Gemini Flash" },
  ]),
}));

function buildParams(commandBody: string, cfg: OpenClawConfig, ctxOverrides?: Partial<MsgContext>) {
  const ctx = {
    Body: commandBody,
    CommandBody: commandBody,
    CommandSource: "text",
    CommandAuthorized: true,
    Provider: "telegram",
    Surface: "telegram",
    ...ctxOverrides,
  } as MsgContext;

  const command = buildCommandContext({
    ctx,
    cfg,
    isGroup: false,
    triggerBodyNormalized: commandBody.trim().toLowerCase(),
    commandAuthorized: true,
  });

  return {
    ctx,
    cfg,
    command,
    directives: parseInlineDirectives(commandBody),
    elevated: { enabled: true, allowed: true, failures: [] },
    sessionKey: "agent:main:main",
    workspaceDir: "/tmp",
    defaultGroupActivation: () => "mention",
    resolvedVerboseLevel: "off" as const,
    resolvedReasoningLevel: "off" as const,
    resolveDefaultThinkingLevel: async () => undefined,
    provider: "telegram",
    model: "test-model",
    contextTokens: 0,
    isGroup: false,
  };
}

describe("handleCommands /allowlist", () => {
  it("lists config + store allowFrom entries", async () => {
    readChannelAllowFromStoreMock.mockResolvedValueOnce(["456"]);

    const cfg = {
      commands: { text: true },
      channels: { telegram: { allowFrom: ["123", "@Alice"] } },
    } as OpenClawConfig;
    const params = buildParams("/allowlist list dm", cfg);
    const result = await handleCommands(params);

    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Channel: telegram");
    expect(result.reply?.text).toContain("DM allowFrom (config): 123, @alice");
    expect(result.reply?.text).toContain("Paired allowFrom (store): 456");
  });

  it("adds entries to config and pairing store", async () => {
    readConfigFileSnapshotMock.mockResolvedValueOnce({
      valid: true,
      parsed: {
        channels: { telegram: { allowFrom: ["123"] } },
      },
    });
    validateConfigObjectWithPluginsMock.mockImplementation((config: unknown) => ({
      ok: true,
      config,
    }));
    addChannelAllowFromStoreEntryMock.mockResolvedValueOnce({
      changed: true,
      allowFrom: ["123", "789"],
    });

    const cfg = {
      commands: { text: true, config: true },
      channels: { telegram: { allowFrom: ["123"] } },
    } as OpenClawConfig;
    const params = buildParams("/allowlist add dm 789", cfg);
    const result = await handleCommands(params);

    expect(result.shouldContinue).toBe(false);
    expect(writeConfigFileMock).toHaveBeenCalledWith(
      expect.objectContaining({
        channels: { telegram: { allowFrom: ["123", "789"] } },
      }),
    );
    expect(addChannelAllowFromStoreEntryMock).toHaveBeenCalledWith({
      channel: "telegram",
      entry: "789",
    });
    expect(result.reply?.text).toContain("DM allowlist added");
  });
});

describe("/models command", () => {
  const cfg = {
    commands: { text: true },
    agents: { defaults: { model: { primary: "anthropic/claude-opus-4-5" } } },
  } as unknown as OpenClawConfig;

  it.each(["discord", "whatsapp"])("lists providers on %s (text)", async (surface) => {
    const params = buildParams("/models", cfg, { Provider: surface, Surface: surface });
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Providers:");
    expect(result.reply?.text).toContain("anthropic");
    expect(result.reply?.text).toContain("Use: /models <provider>");
    expect(result.reply?.text).toContain("Mission Control agents:");
    expect(result.reply?.text).toContain("/models agents main");
  });

  it("lists providers on telegram (buttons)", async () => {
    const params = buildParams("/models", cfg, { Provider: "telegram", Surface: "telegram" });
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toBe("Select a provider for Main or pick an agent:");
    const buttons = (result.reply?.channelData as { telegram?: { buttons?: unknown[][] } })
      ?.telegram?.buttons;
    expect(buttons).toBeDefined();
    expect(buttons?.length).toBeGreaterThan(0);
    const callbackData = (buttons ?? [])
      .flat()
      .map((button) => (button as { callback_data?: string }).callback_data);
    expect(callbackData).toContain("mdl_all");
  });

  it("lists provider models with pagination hints", async () => {
    // Use discord surface for text-based output tests
    const params = buildParams("/models anthropic", cfg, { Surface: "discord" });
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Models (anthropic)");
    expect(result.reply?.text).toContain("page 1/");
    expect(result.reply?.text).toContain("anthropic/claude-opus-4-5");
    expect(result.reply?.text).toContain("Switch: /model <provider/model>");
    expect(result.reply?.text).toContain("All: /models anthropic all");
  });

  it("ignores page argument when all flag is present", async () => {
    // Use discord surface for text-based output tests
    const params = buildParams("/models anthropic 3 all", cfg, { Surface: "discord" });
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Models (anthropic)");
    expect(result.reply?.text).toContain("page 1/1");
    expect(result.reply?.text).toContain("anthropic/claude-opus-4-5");
    expect(result.reply?.text).not.toContain("Page out of range");
  });

  it("errors on out-of-range pages", async () => {
    // Use discord surface for text-based output tests
    const params = buildParams("/models anthropic 4", cfg, { Surface: "discord" });
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Page out of range");
    expect(result.reply?.text).toContain("valid: 1-");
  });

  it("handles unknown providers", async () => {
    const params = buildParams("/models not-a-provider", cfg);
    const result = await handleCommands(params);
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Unknown provider");
    expect(result.reply?.text).toContain("Available providers");
  });

  it("lists configured models outside the curated catalog", async () => {
    const customCfg = {
      commands: { text: true },
      agents: {
        defaults: {
          model: {
            primary: "localai/ultra-chat",
            fallbacks: ["anthropic/claude-opus-4-5"],
          },
          imageModel: "visionpro/studio-v1",
        },
      },
    } as unknown as OpenClawConfig;

    // Use discord surface for text-based output tests
    const providerList = await handleCommands(
      buildParams("/models", customCfg, { Surface: "discord" }),
    );
    expect(providerList.reply?.text).toContain("localai");
    expect(providerList.reply?.text).toContain("visionpro");

    const result = await handleCommands(
      buildParams("/models localai", customCfg, { Surface: "discord" }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Models (localai)");
    expect(result.reply?.text).toContain("localai/ultra-chat");
    expect(result.reply?.text).not.toContain("Unknown provider");
  });

  it("lists agent models with /models agents", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }, { id: "fe" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents", cfgWithAgents, { Surface: "discord", Provider: "discord" }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Agent models:");
    expect(result.reply?.text).toContain("ops: google/gemini-3-pro-preview");
    expect(result.reply?.text).toContain("fe: nvidia/moonshotai/kimi-k2.5");
  });

  it("shows one agent model with /models agents <agentId>", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents ops", cfgWithAgents, { Surface: "discord", Provider: "discord" }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Agent: ops");
    expect(result.reply?.text).toContain("Current model: google/gemini-3-pro-preview");
  });

  it("shows agent buttons on telegram for /models agents", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }, { id: "fe" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents", cfgWithAgents, { Surface: "telegram", Provider: "telegram" }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Select an agent:");
    const buttons = (result.reply?.channelData as { telegram?: { buttons?: unknown[][] } })
      ?.telegram?.buttons;
    expect(buttons).toBeDefined();
    expect(buttons?.length).toBeGreaterThan(0);
    const callbackData = (buttons ?? [])
      .flat()
      .map((button) => (button as { callback_data?: string }).callback_data);
    expect(callbackData).toContain("/models");
  });

  it("shows provider buttons on telegram for /models agents <agentId>", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents ops", cfgWithAgents, {
        Surface: "telegram",
        Provider: "telegram",
      }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Select provider:");
    const buttons = (result.reply?.channelData as { telegram?: { buttons?: unknown[][] } })
      ?.telegram?.buttons;
    expect(buttons).toBeDefined();
    expect(buttons?.length).toBeGreaterThan(0);
  });

  it("updates agent model with /models agents <agentId> <model>", async () => {
    readConfigFileSnapshotMock.mockResolvedValueOnce({
      valid: true,
      parsed: {
        commands: { text: true, config: true },
        channels: { telegram: { configWrites: true } },
        agents: {
          defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
          list: [{ id: "ops", model: "google/gemini-3-pro-preview" }],
        },
      },
    });
    validateConfigObjectWithPluginsMock.mockImplementation((config: unknown) => ({
      ok: true,
      config,
    }));

    const cfgWithAgents = {
      commands: { text: true, config: true },
      channels: { telegram: { configWrites: true } },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents ops anthropic/claude-opus-4-5", cfgWithAgents),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Agent model updated: ops -> anthropic/claude-opus-4-5");
    expect(writeConfigFileMock).toHaveBeenCalledWith(
      expect.objectContaining({
        agents: expect.objectContaining({
          list: expect.arrayContaining([
            expect.objectContaining({
              id: "ops",
              model: "anthropic/claude-opus-4-5",
              subagents: expect.objectContaining({ model: "anthropic/claude-opus-4-5" }),
            }),
          ]),
        }),
      }),
    );
  });

  it("shows provider buttons for /models all on telegram", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops" }, { id: "fe" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models all", cfgWithAgents, { Surface: "telegram", Provider: "telegram" }),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("All agents · Select provider:");
    const buttons = (result.reply?.channelData as { telegram?: { buttons?: unknown[][] } })
      ?.telegram?.buttons;
    expect(buttons).toBeDefined();
    expect(buttons?.length).toBeGreaterThan(0);
  });

  it("updates all agent models with /models all <model>", async () => {
    readConfigFileSnapshotMock.mockResolvedValueOnce({
      valid: true,
      parsed: {
        commands: { text: true, config: true },
        channels: { telegram: { configWrites: true } },
        agents: {
          defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
          list: [{ id: "ops", model: "google/gemini-3-pro-preview" }, { id: "fe" }],
        },
      },
    });
    validateConfigObjectWithPluginsMock.mockImplementation((config: unknown) => ({
      ok: true,
      config,
    }));

    const cfgWithAgents = {
      commands: { text: true, config: true },
      channels: { telegram: { configWrites: true } },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }, { id: "fe" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models all anthropic/claude-opus-4-5", cfgWithAgents),
    );
    expect(result.shouldContinue).toBe(false);
    expect(result.reply?.text).toContain("Updated all agents");
    expect(writeConfigFileMock).toHaveBeenCalledWith(
      expect.objectContaining({
        agents: expect.objectContaining({
          defaults: expect.objectContaining({
            subagents: expect.objectContaining({ model: "anthropic/claude-opus-4-5" }),
          }),
          list: expect.arrayContaining([
            expect.objectContaining({
              id: "ops",
              model: "anthropic/claude-opus-4-5",
              subagents: expect.objectContaining({ model: "anthropic/claude-opus-4-5" }),
            }),
            expect.objectContaining({
              id: "fe",
              model: "anthropic/claude-opus-4-5",
              subagents: expect.objectContaining({ model: "anthropic/claude-opus-4-5" }),
            }),
          ]),
        }),
      }),
    );
  });

  it("shows main-menu button on telegram for /models agents <agentId> <provider>", async () => {
    const cfgWithAgents = {
      commands: { text: true },
      agents: {
        defaults: { model: { primary: "nvidia/moonshotai/kimi-k2.5" } },
        list: [{ id: "ops", model: "google/gemini-3-pro-preview" }],
      },
    } as unknown as OpenClawConfig;

    const result = await handleCommands(
      buildParams("/models agents ops google", cfgWithAgents, {
        Surface: "telegram",
        Provider: "telegram",
      }),
    );
    expect(result.shouldContinue).toBe(false);
    const buttons = (result.reply?.channelData as { telegram?: { buttons?: unknown[][] } })
      ?.telegram?.buttons;
    const callbackData = (buttons ?? [])
      .flat()
      .map((button) => (button as { callback_data?: string }).callback_data);
    expect(callbackData).toContain("/models");
  });
});

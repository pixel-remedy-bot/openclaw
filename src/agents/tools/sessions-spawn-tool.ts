import { Type } from "@sinclair/typebox";
import { execFile } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { promisify } from "node:util";
import type { GatewayMessageChannel } from "../../utils/message-channel.js";
import type { AnyAgentTool } from "./common.js";
import { formatThinkingLevels, normalizeThinkLevel } from "../../auto-reply/thinking.js";
import { loadConfig } from "../../config/config.js";
import { resolveStateDir } from "../../config/paths.js";
import { callGateway } from "../../gateway/call.js";
import { evaluateRunPolicyDecision, persistRunPolicyDecision } from "../../infra/run-policy.js";
import {
  isSubagentSessionKey,
  normalizeAgentId,
  parseAgentSessionKey,
} from "../../routing/session-key.js";
import { resolveUserPath } from "../../utils.js";
import { normalizeDeliveryContext } from "../../utils/delivery-context.js";
import { buildA2ATraceCorrelationId } from "../a2a-trace.js";
import { resolveAgentConfig } from "../agent-scope.js";
import { AGENT_LANE_SUBAGENT } from "../lanes.js";
import { optionalStringEnum } from "../schema/typebox.js";
import { buildSubagentSystemPrompt } from "../subagent-announce.js";
import { registerSubagentRun } from "../subagent-registry.js";
import { jsonResult, readStringParam } from "./common.js";
import {
  resolveDisplaySessionKey,
  resolveInternalSessionKey,
  resolveMainSessionAlias,
} from "./sessions-helpers.js";

type SpawnTaskMode = "VERIFICATION_ONLY" | "TRIVIAL_UI_HOTFIX" | "NON_TRIVIAL_BUILD";

const SessionsSpawnToolSchema = Type.Object({
  task: Type.String(),
  label: Type.Optional(Type.String()),
  agentId: Type.Optional(Type.String()),
  mode: optionalStringEnum(["VERIFICATION_ONLY", "TRIVIAL_UI_HOTFIX", "NON_TRIVIAL_BUILD"] as const),
  verificationOnly: Type.Optional(Type.Boolean()),
  trivialUiHotfix: Type.Optional(Type.Boolean()),
  readOnly: Type.Optional(Type.Boolean()),
  acceptanceCriteria: Type.Optional(Type.Array(Type.String())),
  evidenceRefs: Type.Optional(Type.Array(Type.String())),
  model: Type.Optional(Type.String()),
  thinking: Type.Optional(Type.String()),
  repoPath: Type.Optional(Type.String()),
  repoUrl: Type.Optional(Type.String()),
  baseBranch: Type.Optional(Type.String()),
  workBranch: Type.Optional(Type.String()),
  branch: Type.Optional(Type.String()),
  researchApproved: Type.Optional(Type.Boolean()),
  buildLoopAttempts: Type.Optional(Type.Number({ minimum: 0 })),
  runTimeoutSeconds: Type.Optional(Type.Number({ minimum: 0 })),
  // Back-compat alias. Prefer runTimeoutSeconds.
  timeoutSeconds: Type.Optional(Type.Number({ minimum: 0 })),
  cleanup: optionalStringEnum(["delete", "keep"] as const),
});
const execFileAsync = promisify(execFile);
const CODING_AGENT_IDS = new Set(["backend", "frontend"]);
const CODE_TASK_HINTS = [
  /\bcode\b/i,
  /\bimplement\b/i,
  /\bbuild\b/i,
  /\brefactor\b/i,
  /\bfix\b/i,
  /\bdebug\b/i,
  /\bwrite tests?\b/i,
  /\bapply[_ -]?patch\b/i,
  /\blint\b/i,
  /\bnapraw(?:ić|ic|a|y)?\b/i,
  /\bpopraw(?:ić|ic|a|ki)?\b/i,
  /\bdodaj\b/i,
  /\bzmie[nń]\b/i,
  /\bwdro[zż]\b/i,
  /\bprzer[oó]b\b/i,
  /\bkomponent(?:y|u|em|ach)?\b/i,
  /\bfrontend\b/i,
  /\bbackend\b/i,
  /\brepo(?:zytorium)?\b/i,
  /\bbranch\b/i,
  /\bcommit\b/i,
];

function isLikelyCodingTask(task: string): boolean {
  return CODE_TASK_HINTS.some((pattern) => pattern.test(task));
}

function normalizeTaskMode(raw: string | undefined): SpawnTaskMode | undefined {
  const normalized = raw?.trim().toUpperCase();
  if (
    normalized === "VERIFICATION_ONLY" ||
    normalized === "TRIVIAL_UI_HOTFIX" ||
    normalized === "NON_TRIVIAL_BUILD"
  ) {
    return normalized;
  }
  return undefined;
}

function readStringListParam(params: Record<string, unknown>, key: string): string[] {
  const value = params[key];
  if (!Array.isArray(value)) {
    return [];
  }
  return value
    .filter((entry): entry is string => typeof entry === "string")
    .map((entry) => entry.trim())
    .filter(Boolean);
}

function collectTaskRepoHints(task: string): string[] {
  const hints: string[] = [];
  const folderPhrases = [
    /(?:\bw folderze\b|\bwe folderze\b)\s+["'`]?([^"'`\n,;]+)["'`]?/gi,
    /(?:\bw katalogu\b|\bwe katalogu\b)\s+["'`]?([^"'`\n,;]+)["'`]?/gi,
    /(?:\bin folder\b|\bin the folder\b|\bunder folder\b)\s+["'`]?([^"'`\n,;]+)["'`]?/gi,
    /(?:\bin directory\b|\bin the directory\b)\s+["'`]?([^"'`\n,;]+)["'`]?/gi,
  ];
  for (const re of folderPhrases) {
    for (const match of task.matchAll(re)) {
      const candidate = match[1]?.trim();
      if (candidate) {
        hints.push(candidate);
      }
    }
  }
  const pathLike = /(?:^|\s)(~\/[^\s,;]+|\/[^\s,;]+|\.{1,2}\/[^\s,;]+|[A-Za-z]:\\[^\s,;]+)/g;
  for (const match of task.matchAll(pathLike)) {
    const candidate = match[1]?.trim();
    if (candidate) {
      hints.push(candidate);
    }
  }
  return [...new Set(hints)];
}

async function candidatePaths(raw: string): Promise<string[]> {
  const trimmed = raw.trim();
  if (!trimmed) {
    return [];
  }
  const isPathLike =
    trimmed.includes("/") ||
    trimmed.includes("\\") ||
    trimmed.startsWith("~") ||
    trimmed.startsWith(".") ||
    path.isAbsolute(trimmed);
  if (isPathLike) {
    return [resolveUserPath(trimmed)];
  }
  const candidates = new Set<string>();
  candidates.add(path.resolve(process.cwd(), trimmed));
  candidates.add(path.join(os.homedir(), trimmed));
  candidates.add(path.join(os.homedir(), "Desktop", trimmed));
  candidates.add(path.join(os.homedir(), "Documents", trimmed));
  const reposRoot = path.join(resolveStateDir(), "repos");
  try {
    const owners = await fs.readdir(reposRoot);
    for (const owner of owners) {
      candidates.add(path.join(reposRoot, owner, trimmed));
    }
  } catch {
    // ignore repo index lookup failures
  }
  return [...candidates];
}

async function isLocalDirectory(repoPath: string): Promise<boolean> {
  try {
    const stat = await fs.stat(repoPath);
    return stat.isDirectory();
  } catch {
    return false;
  }
}

async function isLocalGitRepo(repoPath: string): Promise<boolean> {
  if (!(await isLocalDirectory(repoPath))) {
    return false;
  }
  try {
    const { stdout } = await execFileAsync("git", [
      "-C",
      repoPath,
      "rev-parse",
      "--is-inside-work-tree",
    ]);
    return stdout.trim() === "true";
  } catch {
    return false;
  }
}

async function resolveLocalRepoPath(params: {
  task: string;
  explicitRepoPath?: string;
  requireLocalRepo: boolean;
}): Promise<{ repoPath?: string; repoIsGit?: boolean; error?: string }> {
  const explicit = params.explicitRepoPath?.trim();
  const hints = explicit ? [explicit] : collectTaskRepoHints(params.task);
  if (hints.length === 0) {
    return {};
  }
  let firstDirectoryMatch: string | undefined;
  for (const hint of hints) {
    const paths = await candidatePaths(hint);
    for (const candidate of paths) {
      if (!(await isLocalDirectory(candidate))) {
        continue;
      }
      if (await isLocalGitRepo(candidate)) {
        return { repoPath: candidate, repoIsGit: true };
      }
      firstDirectoryMatch ??= candidate;
    }
  }
  if (firstDirectoryMatch) {
    return { repoPath: firstDirectoryMatch, repoIsGit: false };
  }
  if (explicit) {
    return {
      error: `REPO_CONTEXT_BLOCKED: explicit repoPath is not a local project directory (${explicit})`,
    };
  }
  if (!params.requireLocalRepo) {
    return {};
  }
  return {
    error: `REPO_CONTEXT_BLOCKED: could not resolve local project directory from task hints (${hints.join(", ")})`,
  };
}

type RepoContextGuardResult = {
  ok: boolean;
  code?: "REPO_CONTEXT_BLOCKED" | "REPO_ORIGIN_MISMATCH" | "REPO_BRANCH_DRIFT";
  reason?: string;
  repoOrigin?: string;
  repoBranch?: string;
};

type RepoMemoryEntry = {
  repoId?: string;
  repoPath?: string;
  repoUrl?: string;
  branch?: string;
  updatedAt?: string;
};

async function readRepoMemory(stateDir: string): Promise<{
  repos: RepoMemoryEntry[];
  bindings: Array<{ sessionKey?: string; taskId?: string; repoId?: string; updatedAt?: string }>;
}> {
  const registryPath = path.join(stateDir, "workspace", "memory", "REPO_REGISTRY.json");
  const bindingsPath = path.join(stateDir, "workspace", "memory", "SESSION_REPO_BINDINGS.json");
  const [registryRaw, bindingsRaw] = await Promise.all([
    fs.readFile(registryPath, "utf8").catch(() => ""),
    fs.readFile(bindingsPath, "utf8").catch(() => ""),
  ]);
  const registry = registryRaw
    ? (JSON.parse(registryRaw) as { repos?: RepoMemoryEntry[] })
    : { repos: [] };
  const bindings = bindingsRaw
    ? (JSON.parse(bindingsRaw) as {
        bindings?: Array<{
          sessionKey?: string;
          taskId?: string;
          repoId?: string;
          updatedAt?: string;
        }>;
      })
    : { bindings: [] };
  return {
    repos: Array.isArray(registry.repos) ? registry.repos : [],
    bindings: Array.isArray(bindings.bindings) ? bindings.bindings : [],
  };
}

function resolveExpectedRepoFromMemory(params: {
  repos: RepoMemoryEntry[];
  bindings: Array<{ sessionKey?: string; taskId?: string; repoId?: string; updatedAt?: string }>;
  requesterSessionKey: string;
}): { expectedRepoPath?: string; expectedRepoUrl?: string; expectedBranch?: string } {
  const bindingCandidates = params.bindings
    .filter((row) => row.sessionKey === params.requesterSessionKey)
    .toSorted((a, b) => (b.updatedAt ?? "").localeCompare(a.updatedAt ?? ""));
  for (const binding of bindingCandidates) {
    const repo = params.repos.find((row) => row.repoId && row.repoId === binding.repoId);
    if (repo) {
      return {
        expectedRepoPath: repo.repoPath?.trim() || undefined,
        expectedRepoUrl: repo.repoUrl?.trim() || undefined,
        expectedBranch: repo.branch?.trim() || undefined,
      };
    }
  }
  return {};
}

async function evaluateRepoContextGuard(params: {
  repoPath?: string;
  repoIsGit?: boolean;
  expectedRepoUrl?: string;
  expectedBranch?: string;
  requireGitRepo: boolean;
}): Promise<RepoContextGuardResult> {
  const repoPath = params.repoPath?.trim();
  if (!repoPath) {
    return {
      ok: false,
      code: "REPO_CONTEXT_BLOCKED",
      reason: "missing repo path",
    };
  }
  if (!(await isLocalDirectory(repoPath))) {
    return {
      ok: false,
      code: "REPO_CONTEXT_BLOCKED",
      reason: "repo path is not a local directory",
    };
  }
  const repoIsGit = params.repoIsGit ?? (await isLocalGitRepo(repoPath));
  if (params.requireGitRepo && !repoIsGit) {
    return {
      ok: false,
      code: "REPO_CONTEXT_BLOCKED",
      reason: "coding tasks require a local git repository",
    };
  }
  if (!repoIsGit) {
    return { ok: true };
  }

  let repoOrigin = "";
  let repoBranch = "";
  try {
    const { stdout } = await execFileAsync("git", ["-C", repoPath, "remote", "get-url", "origin"]);
    repoOrigin = stdout.trim();
  } catch {
    repoOrigin = "";
  }
  try {
    const { stdout } = await execFileAsync("git", ["-C", repoPath, "branch", "--show-current"]);
    repoBranch = stdout.trim();
  } catch {
    repoBranch = "";
  }

  if (params.expectedRepoUrl && repoOrigin !== params.expectedRepoUrl) {
    return {
      ok: false,
      code: "REPO_ORIGIN_MISMATCH",
      reason: `expected origin ${params.expectedRepoUrl}, got ${repoOrigin || "none"}`,
      repoOrigin,
      repoBranch,
    };
  }
  if (params.expectedBranch && repoBranch !== params.expectedBranch) {
    return {
      ok: false,
      code: "REPO_BRANCH_DRIFT",
      reason: `expected branch ${params.expectedBranch}, got ${repoBranch || "none"}`,
      repoOrigin,
      repoBranch,
    };
  }
  return { ok: true, repoOrigin, repoBranch };
}

function splitModelRef(ref?: string) {
  if (!ref) {
    return { provider: undefined, model: undefined };
  }
  const trimmed = ref.trim();
  if (!trimmed) {
    return { provider: undefined, model: undefined };
  }
  const [provider, model] = trimmed.split("/", 2);
  if (model) {
    return { provider, model };
  }
  return { provider: undefined, model: trimmed };
}

function normalizeModelSelection(value: unknown): string | undefined {
  if (typeof value === "string") {
    const trimmed = value.trim();
    return trimmed || undefined;
  }
  if (!value || typeof value !== "object") {
    return undefined;
  }
  const primary = (value as { primary?: unknown }).primary;
  if (typeof primary === "string" && primary.trim()) {
    return primary.trim();
  }
  return undefined;
}

export function createSessionsSpawnTool(opts?: {
  agentSessionKey?: string;
  agentChannel?: GatewayMessageChannel;
  agentAccountId?: string;
  agentTo?: string;
  agentThreadId?: string | number;
  agentGroupId?: string | null;
  agentGroupChannel?: string | null;
  agentGroupSpace?: string | null;
  sandboxed?: boolean;
  /** Explicit agent ID override for cron/hook sessions where session key parsing may not work. */
  requesterAgentIdOverride?: string;
}): AnyAgentTool {
  return {
    label: "Sessions",
    name: "sessions_spawn",
    description:
      "Spawn a background sub-agent run in an isolated session and announce the result back to the requester chat.",
    parameters: SessionsSpawnToolSchema,
    execute: async (_toolCallId, args) => {
      const params = args as Record<string, unknown>;
      const task = readStringParam(params, "task", { required: true });
      const label = typeof params.label === "string" ? params.label.trim() : "";
      const requestedAgentId = readStringParam(params, "agentId");
      const modelOverride = readStringParam(params, "model");
      const thinkingOverrideRaw = readStringParam(params, "thinking");
      const repoPath = readStringParam(params, "repoPath");
      const repoUrl = readStringParam(params, "repoUrl");
      const baseBranch = readStringParam(params, "baseBranch");
      const workBranch = readStringParam(params, "workBranch");
      const branch = readStringParam(params, "branch");
      const taskModeRaw = readStringParam(params, "mode");
      const taskMode = normalizeTaskMode(taskModeRaw);
      if (taskModeRaw && !taskMode) {
        return jsonResult({
          status: "error",
          error: `Invalid mode "${taskModeRaw}". Use VERIFICATION_ONLY, TRIVIAL_UI_HOTFIX, or NON_TRIVIAL_BUILD.`,
        });
      }
      const verificationOnly = params.verificationOnly === true || taskMode === "VERIFICATION_ONLY";
      const trivialUiHotfix = params.trivialUiHotfix === true || taskMode === "TRIVIAL_UI_HOTFIX";
      const readOnly = params.readOnly === true || verificationOnly;
      const acceptanceCriteria = readStringListParam(params, "acceptanceCriteria");
      const evidenceRefs = readStringListParam(params, "evidenceRefs");
      const researchApproved = params.researchApproved === true;
      const buildLoopAttempts =
        typeof params.buildLoopAttempts === "number" && Number.isFinite(params.buildLoopAttempts)
          ? Math.max(0, Math.floor(params.buildLoopAttempts))
          : 0;
      const cleanup =
        params.cleanup === "keep" || params.cleanup === "delete" ? params.cleanup : "keep";
      const requesterOrigin = normalizeDeliveryContext({
        channel: opts?.agentChannel,
        accountId: opts?.agentAccountId,
        to: opts?.agentTo,
        threadId: opts?.agentThreadId,
      });
      const runTimeoutSeconds = (() => {
        const explicit =
          typeof params.runTimeoutSeconds === "number" && Number.isFinite(params.runTimeoutSeconds)
            ? Math.max(0, Math.floor(params.runTimeoutSeconds))
            : undefined;
        if (explicit !== undefined) {
          return explicit;
        }
        const legacy =
          typeof params.timeoutSeconds === "number" && Number.isFinite(params.timeoutSeconds)
            ? Math.max(0, Math.floor(params.timeoutSeconds))
            : undefined;
        return legacy ?? 0;
      })();
      let modelWarning: string | undefined;
      let policyWarning: string | undefined;
      let modelApplied = false;
      const codingTask = !verificationOnly && isLikelyCodingTask(task);

      const cfg = loadConfig();
      const { mainKey, alias } = resolveMainSessionAlias(cfg);
      const requesterSessionKey = opts?.agentSessionKey;
      if (typeof requesterSessionKey === "string" && isSubagentSessionKey(requesterSessionKey)) {
        return jsonResult({
          status: "forbidden",
          error: "sessions_spawn is not allowed from sub-agent sessions",
        });
      }
      const requesterInternalKey = requesterSessionKey
        ? resolveInternalSessionKey({
            key: requesterSessionKey,
            alias,
            mainKey,
          })
        : alias;
      const requesterDisplayKey = resolveDisplaySessionKey({
        key: requesterInternalKey,
        alias,
        mainKey,
      });

      const requesterAgentId = normalizeAgentId(
        opts?.requesterAgentIdOverride ?? parseAgentSessionKey(requesterInternalKey)?.agentId,
      );
      const targetAgentId = requestedAgentId
        ? normalizeAgentId(requestedAgentId)
        : requesterAgentId;
      const childIdem = crypto.randomUUID();
      const targetIsCodingAgent = CODING_AGENT_IDS.has(targetAgentId);
      const isCodeTaskForPolicy = !verificationOnly && (codingTask || targetIsCodingAgent);
      const taskPreamble: string[] = [];
      if (taskMode) {
        taskPreamble.push(`Mode: ${taskMode}`);
      } else if (verificationOnly) {
        taskPreamble.push("Mode: VERIFICATION_ONLY");
      } else if (trivialUiHotfix) {
        taskPreamble.push("Mode: TRIVIAL_UI_HOTFIX");
      }
      if (readOnly) {
        taskPreamble.push("Execution: READ_ONLY");
      }
      if (acceptanceCriteria.length > 0) {
        taskPreamble.push("Acceptance Criteria:");
        acceptanceCriteria.forEach((criterion, index) => {
          taskPreamble.push(`${index + 1}. ${criterion}`);
        });
      }
      if (evidenceRefs.length > 0) {
        taskPreamble.push("Evidence References:");
        evidenceRefs.forEach((evidenceRef, index) => {
          taskPreamble.push(`${index + 1}. ${evidenceRef}`);
        });
      }
      const taskForChild =
        taskPreamble.length > 0 ? `${taskPreamble.join("\n")}\n\n${task}` : task;
      if (targetAgentId !== requesterAgentId) {
        const allowAgents = resolveAgentConfig(cfg, requesterAgentId)?.subagents?.allowAgents ?? [];
        const allowAny = allowAgents.some((value) => value.trim() === "*");
        const normalizedTargetId = targetAgentId.toLowerCase();
        const allowSet = new Set(
          allowAgents
            .filter((value) => value.trim() && value.trim() !== "*")
            .map((value) => normalizeAgentId(value).toLowerCase()),
        );
        if (!allowAny && !allowSet.has(normalizedTargetId)) {
          const allowedText = allowAny
            ? "*"
            : allowSet.size > 0
              ? Array.from(allowSet).join(", ")
              : "none";
          const routingDecision = evaluateRunPolicyDecision({
            runId: childIdem,
            subject: "tool.sessions_spawn",
            actorAgentId: requesterAgentId,
            requesterAgentId,
            targetAgentId,
            sessionKey: requesterInternalKey,
            metadata: {
              task: taskForChild,
              repoPath: null,
              repoIsGit: null,
              repoContextCode: null,
              repoContextReason: null,
              taskMode: taskMode ?? null,
              verificationOnly,
              trivialUiHotfix,
              readOnly,
              acceptanceCriteriaCount: acceptanceCriteria.length,
              evidenceRefCount: evidenceRefs.length,
              researchApproved,
              buildLoopAttempts,
              cleanup,
              label: label || null,
              runTimeoutSeconds,
            },
          });
          try {
            await persistRunPolicyDecision({
              ...routingDecision,
              decision: "deny",
              reason: `ROUTING_BLOCKED: agentId is not allowed for sessions_spawn (allowed: ${allowedText})`,
            });
          } catch {
            return jsonResult({
              status: "error",
              error: "sessions_spawn policy audit persistence failed",
            });
          }
          return jsonResult({
            status: "forbidden",
            error: `ROUTING_BLOCKED: agentId is not allowed for sessions_spawn (allowed: ${allowedText})`,
          });
        }
      }
      const repoResolution = await resolveLocalRepoPath({
        task: taskForChild,
        explicitRepoPath: repoPath,
        requireLocalRepo: codingTask || targetIsCodingAgent,
      });
      const resolvedRepoPath = repoResolution.repoPath;
      const resolvedRepoIsGit = repoResolution.repoIsGit;
      const stateDir = resolveStateDir();
      const memory = await readRepoMemory(stateDir).catch(() => ({ repos: [], bindings: [] }));
      const memoryExpected = resolveExpectedRepoFromMemory({
        repos: memory.repos,
        bindings: memory.bindings,
        requesterSessionKey: requesterInternalKey,
      });
      const effectiveRepoPath = resolvedRepoPath ?? memoryExpected.expectedRepoPath;
      const repoGuardRequired =
        codingTask ||
        targetIsCodingAgent ||
        Boolean(effectiveRepoPath) ||
        Boolean(repoUrl) ||
        Boolean(workBranch) ||
        Boolean(branch) ||
        Boolean(baseBranch) ||
        Boolean(memoryExpected.expectedRepoPath) ||
        Boolean(memoryExpected.expectedRepoUrl) ||
        Boolean(memoryExpected.expectedBranch);
      const repoGuard = repoGuardRequired
        ? await evaluateRepoContextGuard({
            repoPath: effectiveRepoPath,
            repoIsGit: resolvedRepoIsGit,
            expectedRepoUrl: repoUrl || memoryExpected.expectedRepoUrl,
            expectedBranch: workBranch || branch || baseBranch || memoryExpected.expectedBranch,
            requireGitRepo: codingTask || targetIsCodingAgent,
          })
        : ({ ok: true } as RepoContextGuardResult);

      if (repoResolution.error || !repoGuard.ok) {
        const repoPolicyCode = repoGuard.code ?? "REPO_CONTEXT_BLOCKED";
        const repoPolicyReason = repoResolution.error ?? `${repoPolicyCode}: ${repoGuard.reason}`;
        const blockedDecision = evaluateRunPolicyDecision({
          runId: childIdem,
          subject: "tool.sessions_spawn",
          actorAgentId: requesterAgentId,
          requesterAgentId,
          targetAgentId,
          sessionKey: requesterInternalKey,
          metadata: {
            task: taskForChild,
            repoPath: effectiveRepoPath ?? null,
            repoIsGit: typeof resolvedRepoIsGit === "boolean" ? resolvedRepoIsGit : null,
            repoOrigin: repoGuard.repoOrigin || null,
            repoBranch: repoGuard.repoBranch || null,
            repoContextCode: repoPolicyCode,
            repoContextReason: repoPolicyReason,
            taskMode: taskMode ?? null,
            verificationOnly,
            trivialUiHotfix,
            readOnly,
            acceptanceCriteriaCount: acceptanceCriteria.length,
            evidenceRefCount: evidenceRefs.length,
            baseBranch: baseBranch ?? null,
            workBranch: workBranch ?? null,
            isCodeTask: isCodeTaskForPolicy,
            researchApproved,
            buildLoopAttempts,
            cleanup,
            label: label || null,
            runTimeoutSeconds,
          },
        });
        try {
          await persistRunPolicyDecision({
            ...blockedDecision,
            decision: "deny",
            reason: repoPolicyReason,
          });
        } catch {
          return jsonResult({
            status: "error",
            error: "sessions_spawn policy audit persistence failed",
          });
        }
        return jsonResult({
          status: "forbidden",
          error: repoPolicyReason,
        });
      }

      const runPolicyDecision = evaluateRunPolicyDecision({
        runId: childIdem,
        subject: "tool.sessions_spawn",
        actorAgentId: requesterAgentId,
        requesterAgentId,
        targetAgentId,
        sessionKey: requesterInternalKey,
        metadata: {
          task: taskForChild,
          repoPath: effectiveRepoPath ?? null,
          repoIsGit: typeof resolvedRepoIsGit === "boolean" ? resolvedRepoIsGit : null,
          repoOrigin: repoGuard.repoOrigin || null,
          repoBranch: repoGuard.repoBranch || null,
          repoContextCode: null,
          repoContextReason: null,
          taskMode: taskMode ?? null,
          verificationOnly,
          trivialUiHotfix,
          readOnly,
          acceptanceCriteriaCount: acceptanceCriteria.length,
          evidenceRefCount: evidenceRefs.length,
          baseBranch: baseBranch ?? null,
          workBranch: workBranch ?? null,
          isCodeTask: isCodeTaskForPolicy,
          researchApproved,
          buildLoopAttempts,
          cleanup,
          label: label || null,
          runTimeoutSeconds,
        },
      });
      try {
        await persistRunPolicyDecision(runPolicyDecision);
      } catch {
        return jsonResult({
          status: "error",
          error: "sessions_spawn policy audit persistence failed",
        });
      }
      if (runPolicyDecision.decision !== "allow") {
        const blockedMessage =
          runPolicyDecision.decision === "require_approval"
            ? `sessions_spawn requires approval: ${runPolicyDecision.reason}`
            : `sessions_spawn blocked by policy: ${runPolicyDecision.reason}`;
        return jsonResult({
          status: "forbidden",
          error: blockedMessage,
        });
      }
      const childSessionKey = `agent:${targetAgentId}:subagent:${crypto.randomUUID()}`;
      const spawnedByKey = requesterInternalKey;
      const targetAgentConfig = resolveAgentConfig(cfg, targetAgentId);
      const resolvedModel =
        normalizeModelSelection(modelOverride) ??
        normalizeModelSelection(targetAgentConfig?.subagents?.model) ??
        normalizeModelSelection(cfg.agents?.defaults?.subagents?.model);

      const resolvedThinkingDefaultRaw =
        readStringParam(targetAgentConfig?.subagents ?? {}, "thinking") ??
        readStringParam(cfg.agents?.defaults?.subagents ?? {}, "thinking");

      let thinkingOverride: string | undefined;
      const thinkingCandidateRaw = thinkingOverrideRaw || resolvedThinkingDefaultRaw;
      if (thinkingCandidateRaw) {
        const normalized = normalizeThinkLevel(thinkingCandidateRaw);
        if (!normalized) {
          const { provider, model } = splitModelRef(resolvedModel);
          const hint = formatThinkingLevels(provider, model);
          return jsonResult({
            status: "error",
            error: `Invalid thinking level "${thinkingCandidateRaw}". Use one of: ${hint}.`,
          });
        }
        thinkingOverride = normalized;
      }
      if (resolvedModel) {
        try {
          await callGateway({
            method: "sessions.patch",
            params: { key: childSessionKey, model: resolvedModel },
            timeoutMs: 10_000,
          });
          modelApplied = true;
        } catch (err) {
          const messageText =
            err instanceof Error ? err.message : typeof err === "string" ? err : "error";
          const recoverable =
            messageText.includes("invalid model") || messageText.includes("model not allowed");
          if (!recoverable) {
            return jsonResult({
              status: "error",
              error: messageText,
              childSessionKey,
            });
          }
          modelWarning = messageText;
        }
      }
      const childSystemPrompt = buildSubagentSystemPrompt({
        requesterSessionKey,
        requesterOrigin,
        childSessionKey,
        label: label || undefined,
        task: taskForChild,
      });

      let childRunId: string = childIdem;
      try {
        const response = await callGateway<{ runId: string }>({
          method: "agent",
          params: {
            message: taskForChild,
            sessionKey: childSessionKey,
            channel: requesterOrigin?.channel,
            to: requesterOrigin?.to ?? undefined,
            accountId: requesterOrigin?.accountId ?? undefined,
            threadId:
              requesterOrigin?.threadId != null ? String(requesterOrigin.threadId) : undefined,
            idempotencyKey: childIdem,
            deliver: false,
            lane: AGENT_LANE_SUBAGENT,
            extraSystemPrompt: childSystemPrompt,
            thinking: thinkingOverride,
            timeout: runTimeoutSeconds > 0 ? runTimeoutSeconds : undefined,
            label: label || undefined,
            spawnedBy: spawnedByKey,
            groupId: opts?.agentGroupId ?? undefined,
            groupChannel: opts?.agentGroupChannel ?? undefined,
            groupSpace: opts?.agentGroupSpace ?? undefined,
          },
          timeoutMs: 10_000,
        });
        if (typeof response?.runId === "string" && response.runId) {
          childRunId = response.runId;
        }
      } catch (err) {
        const messageText =
          err instanceof Error ? err.message : typeof err === "string" ? err : "error";
        return jsonResult({
          status: "error",
          error: messageText,
          childSessionKey,
          runId: childRunId,
        });
      }
      if (childRunId !== childIdem) {
        try {
          await persistRunPolicyDecision({
            ...runPolicyDecision,
            runId: childRunId,
            reason: `${runPolicyDecision.reason}; run id remapped from idempotency key`,
          });
        } catch {
          policyWarning = "sessions_spawn policy remap audit persistence failed";
        }
      }

      registerSubagentRun({
        runId: childRunId,
        childSessionKey,
        requesterSessionKey: requesterInternalKey,
        requesterOrigin,
        requesterDisplayKey,
        task: taskForChild,
        cleanup,
        label: label || undefined,
        runTimeoutSeconds,
      });

      return jsonResult({
        status: "accepted",
        childSessionKey,
        runId: childRunId,
        correlationId: buildA2ATraceCorrelationId(childRunId),
        repoPath: effectiveRepoPath,
        repoIsGit: resolvedRepoIsGit,
        modelApplied: resolvedModel ? modelApplied : undefined,
        warning: [modelWarning, policyWarning].filter(Boolean).join("; ") || undefined,
      });
    },
  };
}

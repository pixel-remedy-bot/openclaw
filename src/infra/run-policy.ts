import fs from "node:fs/promises";
import path from "node:path";
import { resolveStateDir } from "../config/paths.js";

export type RunPolicyDecision = "allow" | "deny" | "require_approval";

export type RunPolicySubject = "gateway.agent.run" | "tool.sessions_spawn" | "tool.openclaw.call";

export type RunPolicyDecisionSnapshot = {
  runId: string;
  subject: RunPolicySubject;
  policyVersion: string;
  decision: RunPolicyDecision;
  reason: string;
  evaluatedAtMs: number;
  evaluatedAtUtc: string;
  actorAgentId?: string;
  requesterAgentId?: string;
  targetAgentId?: string;
  sessionKey?: string;
  metadata?: Record<string, unknown>;
};

type RunPolicyTaskMode = "VERIFICATION_ONLY" | "TRIVIAL_UI_HOTFIX" | "NON_TRIVIAL_BUILD";

const RUN_POLICY_VERSION = "phase2-hard-gates-v2";
const CODING_LANES = new Set(["backend", "frontend"]);
const CODE_INTENT_PATTERNS = [
  /\bcode\b/i,
  /\bimplement\b/i,
  /\bbuild\b/i,
  /\brefactor\b/i,
  /\bfix\b/i,
  /\bdebug\b/i,
  /\bwrite tests?\b/i,
  /\bedit files?\b/i,
  /\bapply[_ -]?patch\b/i,
  /\bpull request\b/i,
  /\bcompile\b/i,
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
const SIMPLE_UI_HOTFIX_HINTS = [
  /\bhotfix\b/i,
  /\bui\b/i,
  /\bcss\b/i,
  /\bstyle\b/i,
  /\btheme[- ]?color\b/i,
  /\bmobile safari\b/i,
  /\bhero\b/i,
  /\bborder\b/i,
  /\bcopy\b/i,
  /\btekst\b/i,
  /\bramk(?:a|i|ę|e)\b/i,
  /\bmotyw\b/i,
  /\bkolor\b/i,
];
const COMPLEX_WORK_HINTS = [
  /\bbackend\b/i,
  /\bapi\b/i,
  /\bdatabase\b/i,
  /\bdb\b/i,
  /\bschema\b/i,
  /\bmigration\b/i,
  /\brefactor\b/i,
  /\barchitecture\b/i,
  /\bsecurity\b/i,
  /\bauth\b/i,
  /\bperformance\b/i,
  /\bperf\b/i,
  /\bseo\b/i,
  /\be2e\b/i,
];
const FEATURE_HINT = /\bfeature\b/i;
const NEGATED_NEW_FEATURE_HINT = /\b(?:nie|not|no)\s+(?:a\s+)?new\s+feature\b|\bnie\s+now(?:y|a)\s+feature\b/i;
const TASK_MODES = new Set<RunPolicyTaskMode>([
  "VERIFICATION_ONLY",
  "TRIVIAL_UI_HOTFIX",
  "NON_TRIVIAL_BUILD",
]);
const writerQueues = new Map<string, Promise<void>>();

function nowIso(timestampMs: number) {
  return new Date(timestampMs).toISOString();
}

function normalizePathSegment(value: string) {
  const normalized = value.trim().replace(/[^a-zA-Z0-9._-]/g, "_");
  return normalized || "unknown";
}

function queueWrite(filePath: string, op: () => Promise<void>) {
  const prev = writerQueues.get(filePath) ?? Promise.resolve();
  const next = prev.then(op).catch(() => undefined);
  writerQueues.set(filePath, next);
  return next;
}

function getMetadataString(metadata: Record<string, unknown> | undefined, key: string) {
  const value = metadata?.[key];
  return typeof value === "string" ? value.trim() : "";
}

function isCodeIntent(metadata?: Record<string, unknown>) {
  const explicit = metadata?.isCodeTask;
  if (typeof explicit === "boolean") {
    return explicit;
  }
  const textCandidates = [
    getMetadataString(metadata, "message"),
    getMetadataString(metadata, "task"),
  ];
  const text = textCandidates.filter(Boolean).join("\n");
  if (!text) {
    return false;
  }
  return CODE_INTENT_PATTERNS.some((pattern) => pattern.test(text));
}

function hasRepoContext(metadata?: Record<string, unknown>) {
  return Boolean(getMetadataString(metadata, "repoPath"));
}

function getMetadataNumber(metadata: Record<string, unknown> | undefined, key: string) {
  const value = metadata?.[key];
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

function getMetadataBoolean(metadata: Record<string, unknown> | undefined, key: string) {
  const value = metadata?.[key];
  return typeof value === "boolean" ? value : undefined;
}

function getTaskMode(metadata?: Record<string, unknown>): RunPolicyTaskMode | undefined {
  const raw = getMetadataString(metadata, "taskMode").toUpperCase();
  if (raw) {
    return TASK_MODES.has(raw as RunPolicyTaskMode) ? (raw as RunPolicyTaskMode) : undefined;
  }
  const textCandidates = [
    getMetadataString(metadata, "message"),
    getMetadataString(metadata, "task"),
  ];
  const text = textCandidates.filter(Boolean).join("\n");
  if (!text) {
    return undefined;
  }
  const match = text.match(/\bmode\s*:\s*(VERIFICATION_ONLY|TRIVIAL_UI_HOTFIX|NON_TRIVIAL_BUILD)\b/i);
  if (!match) {
    return undefined;
  }
  const fromText = (match[1] ?? "").toUpperCase();
  return TASK_MODES.has(fromText as RunPolicyTaskMode) ? (fromText as RunPolicyTaskMode) : undefined;
}

function isVerificationOnlyIntent(metadata?: Record<string, unknown>) {
  if (getMetadataBoolean(metadata, "verificationOnly") === true) {
    return true;
  }
  return getTaskMode(metadata) === "VERIFICATION_ONLY";
}

function isResearchApproved(metadata?: Record<string, unknown>) {
  if (getMetadataBoolean(metadata, "researchApproved") === true) {
    return true;
  }
  const marker = getMetadataString(metadata, "researchGate");
  return marker.toLowerCase() === "approved";
}

function hasBuildLoopExceeded(metadata?: Record<string, unknown>) {
  const attempts = getMetadataNumber(metadata, "buildLoopAttempts");
  return (attempts ?? 0) >= 3;
}

function isSimpleUiHotfixIntent(metadata?: Record<string, unknown>) {
  const mode = getTaskMode(metadata);
  if (mode === "TRIVIAL_UI_HOTFIX") {
    return true;
  }
  if (mode === "VERIFICATION_ONLY" || mode === "NON_TRIVIAL_BUILD") {
    return false;
  }
  const explicit = metadata?.trivialUiHotfix;
  if (typeof explicit === "boolean") {
    return explicit;
  }
  const textCandidates = [
    getMetadataString(metadata, "message"),
    getMetadataString(metadata, "task"),
  ];
  const text = textCandidates.filter(Boolean).join("\n");
  if (!text) {
    return false;
  }
  const hasUiHotfixHint = SIMPLE_UI_HOTFIX_HINTS.some((pattern) => pattern.test(text));
  if (!hasUiHotfixHint) {
    return false;
  }
  const hasComplexHint = COMPLEX_WORK_HINTS.some((pattern) => pattern.test(text));
  if (hasComplexHint) {
    return false;
  }
  const mentionsFeature = FEATURE_HINT.test(text);
  if (mentionsFeature && !NEGATED_NEW_FEATURE_HINT.test(text)) {
    return false;
  }
  return true;
}

export function evaluateRunPolicyDecision(params: {
  runId: string;
  subject: RunPolicySubject;
  actorAgentId?: string;
  requesterAgentId?: string;
  targetAgentId?: string;
  sessionKey?: string;
  metadata?: Record<string, unknown>;
}): RunPolicyDecisionSnapshot {
  const evaluatedAtMs = Date.now();
  const runId = params.runId.trim();
  if (!runId) {
    return {
      runId: "unknown",
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason: "missing run id",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }

  const verificationOnly = isVerificationOnlyIntent(params.metadata);
  const isCodeTask = !verificationOnly && isCodeIntent(params.metadata);
  const isSimpleUiHotfix = isSimpleUiHotfixIntent(params.metadata);
  const targetAgentId = params.targetAgentId?.trim().toLowerCase();
  const targetIsCodingLane = Boolean(targetAgentId && CODING_LANES.has(targetAgentId));
  const repoContextCode = getMetadataString(params.metadata, "repoContextCode");

  const spawnedBy = getMetadataString(params.metadata, "spawnedBy");
  const researchGateRequired =
    params.subject === "tool.sessions_spawn" ||
    (params.subject === "gateway.agent.run" && !spawnedBy);
  if (isCodeTask && researchGateRequired && !isSimpleUiHotfix && !isResearchApproved(params.metadata)) {
    return {
      runId,
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason: "RESEARCH_GATE_BLOCKED: approved research brief required before coding",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }

  if (verificationOnly && params.subject === "tool.sessions_spawn") {
    const acceptanceCriteriaCount = getMetadataNumber(params.metadata, "acceptanceCriteriaCount") ?? 0;
    const evidenceRefCount = getMetadataNumber(params.metadata, "evidenceRefCount") ?? 0;
    if (acceptanceCriteriaCount > 0 && evidenceRefCount <= 0) {
      return {
        runId,
        subject: params.subject,
        policyVersion: RUN_POLICY_VERSION,
        decision: "deny",
        reason: "EVIDENCE_GAP: verification-only tasks require evidenceRefs for requested acceptance criteria",
        evaluatedAtMs,
        evaluatedAtUtc: nowIso(evaluatedAtMs),
        actorAgentId: params.actorAgentId,
        requesterAgentId: params.requesterAgentId,
        targetAgentId: params.targetAgentId,
        sessionKey: params.sessionKey,
        metadata: params.metadata,
      };
    }
  }

  if (isCodeTask && hasBuildLoopExceeded(params.metadata)) {
    return {
      runId,
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason: "BUILD_LOOP_BLOCKED: build loop exceeded max retries",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }

  if ((isCodeTask || (params.subject === "tool.sessions_spawn" && targetIsCodingLane)) && repoContextCode) {
    const hardRepoCodes = new Set([
      "REPO_CONTEXT_BLOCKED",
      "REPO_ORIGIN_MISMATCH",
      "REPO_BRANCH_DRIFT",
    ]);
    if (hardRepoCodes.has(repoContextCode)) {
      return {
        runId,
        subject: params.subject,
        policyVersion: RUN_POLICY_VERSION,
        decision: "deny",
        reason: `${repoContextCode}: repository context check failed`,
        evaluatedAtMs,
        evaluatedAtUtc: nowIso(evaluatedAtMs),
        actorAgentId: params.actorAgentId,
        requesterAgentId: params.requesterAgentId,
        targetAgentId: params.targetAgentId,
        sessionKey: params.sessionKey,
        metadata: params.metadata,
      };
    }
  }

  if (params.subject === "gateway.agent.run" && isCodeTask && targetAgentId === "main") {
    return {
      runId,
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason: "MAIN_NO_CODE: coding task must not run on main agent",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }
  if (
    params.subject === "gateway.agent.run" &&
    isCodeTask &&
    targetAgentId &&
    targetAgentId !== "main" &&
    !CODING_LANES.has(targetAgentId)
  ) {
    return {
      runId,
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason: "ROUTING_BLOCKED: coding run routed to non-coding lane",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }

  if (params.subject === "tool.sessions_spawn" && isCodeTask && targetAgentId) {
    if (!CODING_LANES.has(targetAgentId)) {
      return {
        runId,
        subject: params.subject,
        policyVersion: RUN_POLICY_VERSION,
        decision: "deny",
        reason: "ROUTING_BLOCKED: coding tasks can target only backend|frontend",
        evaluatedAtMs,
        evaluatedAtUtc: nowIso(evaluatedAtMs),
        actorAgentId: params.actorAgentId,
        requesterAgentId: params.requesterAgentId,
        targetAgentId: params.targetAgentId,
        sessionKey: params.sessionKey,
        metadata: params.metadata,
      };
    }
    if (!hasRepoContext(params.metadata)) {
      return {
        runId,
        subject: params.subject,
        policyVersion: RUN_POLICY_VERSION,
        decision: "deny",
        reason:
          "REPO_CONTEXT_BLOCKED: coding tasks require local project context (repoPath or task folder hint)",
        evaluatedAtMs,
        evaluatedAtUtc: nowIso(evaluatedAtMs),
        actorAgentId: params.actorAgentId,
        requesterAgentId: params.requesterAgentId,
        targetAgentId: params.targetAgentId,
        sessionKey: params.sessionKey,
        metadata: params.metadata,
      };
    }
  }

  if (params.subject === "tool.sessions_spawn" && targetIsCodingLane && !hasRepoContext(params.metadata)) {
    return {
      runId,
      subject: params.subject,
      policyVersion: RUN_POLICY_VERSION,
      decision: "deny",
      reason:
        "REPO_CONTEXT_BLOCKED: frontend/backend spawns require explicit local repository context (repoPath or task folder hint)",
      evaluatedAtMs,
      evaluatedAtUtc: nowIso(evaluatedAtMs),
      actorAgentId: params.actorAgentId,
      requesterAgentId: params.requesterAgentId,
      targetAgentId: params.targetAgentId,
      sessionKey: params.sessionKey,
      metadata: params.metadata,
    };
  }

  return {
    runId,
    subject: params.subject,
    policyVersion: RUN_POLICY_VERSION,
    decision: "allow",
    reason: "phase2 hard gates baseline",
    evaluatedAtMs,
    evaluatedAtUtc: nowIso(evaluatedAtMs),
    actorAgentId: params.actorAgentId,
    requesterAgentId: params.requesterAgentId,
    targetAgentId: params.targetAgentId,
    sessionKey: params.sessionKey,
    metadata: params.metadata,
  };
}

export async function persistRunPolicyDecision(
  snapshot: RunPolicyDecisionSnapshot,
  env: NodeJS.ProcessEnv = process.env,
) {
  const root = path.join(resolveStateDir(env), "logs", "run-policy");
  const eventsPath = path.join(root, "events.jsonl");
  const runDir = path.join(root, "runs", normalizePathSegment(snapshot.runId));
  const snapshotPath = path.join(runDir, "run_policy_snapshot.json");
  const eventLine = `${JSON.stringify(snapshot)}\n`;

  await queueWrite(eventsPath, async () => {
    await fs.mkdir(root, { recursive: true });
    await fs.appendFile(eventsPath, eventLine, "utf8");
  });

  await queueWrite(snapshotPath, async () => {
    await fs.mkdir(runDir, { recursive: true });
    try {
      await fs.writeFile(snapshotPath, `${JSON.stringify(snapshot, null, 2)}\n`, {
        encoding: "utf8",
        flag: "wx",
      });
    } catch (err) {
      const code = (err as { code?: string } | undefined)?.code;
      if (code !== "EEXIST") {
        throw err;
      }
    }
  });

  return { eventsPath, snapshotPath };
}

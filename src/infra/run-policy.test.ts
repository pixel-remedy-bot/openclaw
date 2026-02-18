import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { describe, expect, it } from "vitest";
import {
  evaluateRunPolicyDecision,
  persistRunPolicyDecision,
  type RunPolicyDecisionSnapshot,
} from "./run-policy.js";

describe("run policy", () => {
  it("denies coding runs on main agent", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "run-main-code",
      subject: "gateway.agent.run",
      actorAgentId: "main",
      targetAgentId: "main",
      sessionKey: "agent:main:main",
      metadata: {
        message: "Please implement API endpoint and fix tests",
        researchApproved: true,
      },
    });
    expect(decision.decision).toBe("deny");
    expect(decision.reason).toContain("MAIN_NO_CODE");
  });

  it("blocks coding runs on non-standard lanes with routing hard gate", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "run-custom-code",
      subject: "gateway.agent.run",
      actorAgentId: "main",
      targetAgentId: "ops",
      sessionKey: "agent:ops:main",
      metadata: {
        message: "Refactor build script and patch lint warnings",
        researchApproved: true,
      },
    });
    expect(decision.decision).toBe("deny");
    expect(decision.reason).toContain("ROUTING_BLOCKED");
  });

  it("enforces research, routing, and repo hard gates for sessions_spawn", () => {
    const missingResearch = evaluateRunPolicyDecision({
      runId: "spawn-research-blocked",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "backend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
      },
    });
    expect(missingResearch.decision).toBe("deny");
    expect(missingResearch.reason).toContain("RESEARCH_GATE_BLOCKED");

    const blockedLane = evaluateRunPolicyDecision({
      runId: "spawn-lane-blocked",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "ops",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
        researchApproved: true,
      },
    });
    expect(blockedLane.decision).toBe("deny");
    expect(blockedLane.reason).toContain("ROUTING_BLOCKED");

    const missingRepo = evaluateRunPolicyDecision({
      runId: "spawn-repo-blocked",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "backend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
        researchApproved: true,
      },
    });
    expect(missingRepo.decision).toBe("deny");
    expect(missingRepo.reason).toContain("REPO_CONTEXT_BLOCKED");

    const originMismatch = evaluateRunPolicyDecision({
      runId: "spawn-origin-mismatch",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "backend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
        researchApproved: true,
        repoPath: "/tmp/repo",
        repoContextCode: "REPO_ORIGIN_MISMATCH",
      },
    });
    expect(originMismatch.decision).toBe("deny");
    expect(originMismatch.reason).toContain("REPO_ORIGIN_MISMATCH");

    const loopBlocked = evaluateRunPolicyDecision({
      runId: "spawn-build-loop",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "backend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
        researchApproved: true,
        repoPath: "/tmp/repo",
        buildLoopAttempts: 3,
      },
    });
    expect(loopBlocked.decision).toBe("deny");
    expect(loopBlocked.reason).toContain("BUILD_LOOP_BLOCKED");

    const allowed = evaluateRunPolicyDecision({
      runId: "spawn-allowed",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "backend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Implement feature and write tests",
        repoPath: "/tmp/repo",
        researchApproved: true,
        buildLoopAttempts: 1,
      },
    });
    expect(allowed.decision).toBe("allow");
  });

  it("treats Polish coding intent as code task and enforces research gate", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-polish-code-intent",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Popraw frontend i dodaj komponenty na stronie",
      },
    });
    expect(decision.decision).toBe("deny");
    expect(decision.reason).toContain("RESEARCH_GATE_BLOCKED");
  });

  it("allows simple UI hotfix spawn without research approval marker", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-ui-hotfix-allowed",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Hotfix UI: usun ramke flagi, usun tekst hero i ustaw ciemny theme-color dla mobile Safari, nie nowy feature",
        repoPath: "/tmp/repo",
      },
    });
    expect(decision.decision).toBe("allow");
  });

  it("treats explicit verification mode as read-only and skips research gate", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-verification-only",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Verify if UI changes are present",
        taskMode: "VERIFICATION_ONLY",
        repoPath: "/tmp/repo",
      },
    });
    expect(decision.decision).toBe("allow");
  });

  it("parses mode marker from task text when taskMode field is missing", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-verification-from-text-mode",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Mode: VERIFICATION_ONLY\n\nVerify if UI changes are present",
        repoPath: "/tmp/repo",
      },
    });
    expect(decision.decision).toBe("allow");
  });

  it("requires evidence refs when verification-only run carries acceptance criteria", () => {
    const missingEvidence = evaluateRunPolicyDecision({
      runId: "spawn-verification-missing-evidence",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Verify if all UI changes are present",
        taskMode: "VERIFICATION_ONLY",
        repoPath: "/tmp/repo",
        acceptanceCriteriaCount: 3,
        evidenceRefCount: 0,
      },
    });
    expect(missingEvidence.decision).toBe("deny");
    expect(missingEvidence.reason).toContain("EVIDENCE_GAP");

    const withEvidence = evaluateRunPolicyDecision({
      runId: "spawn-verification-with-evidence",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Verify if all UI changes are present",
        taskMode: "VERIFICATION_ONLY",
        repoPath: "/tmp/repo",
        acceptanceCriteriaCount: 3,
        evidenceRefCount: 2,
      },
    });
    expect(withEvidence.decision).toBe("allow");
  });

  it("enforces research gate for explicit non-trivial mode even with hotfix-like text", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-non-trivial-hotfix-text",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "Popraw frontend hotfix UI: remove border and update theme-color",
        taskMode: "NON_TRIVIAL_BUILD",
        repoPath: "/tmp/repo",
      },
    });
    expect(decision.decision).toBe("deny");
    expect(decision.reason).toContain("RESEARCH_GATE_BLOCKED");
  });

  it("requires repo context for frontend/backend spawn even without explicit code keywords", () => {
    const decision = evaluateRunPolicyDecision({
      runId: "spawn-coding-lane-missing-repo",
      subject: "tool.sessions_spawn",
      actorAgentId: "main",
      requesterAgentId: "main",
      targetAgentId: "frontend",
      sessionKey: "agent:main:main",
      metadata: {
        task: "sprawdź status",
        researchApproved: true,
      },
    });
    expect(decision.decision).toBe("deny");
    expect(decision.reason).toContain("REPO_CONTEXT_BLOCKED");
  });

  it("writes append-only events and immutable run policy snapshot", async () => {
    const stateDir = await fs.mkdtemp(path.join(os.tmpdir(), "openclaw-run-policy-"));
    const env = {
      ...process.env,
      OPENCLAW_STATE_DIR: stateDir,
    } as NodeJS.ProcessEnv;

    try {
      const first = evaluateRunPolicyDecision({
        runId: "run/alpha",
        subject: "gateway.agent.run",
        actorAgentId: "main",
        targetAgentId: "main",
        sessionKey: "agent:main:main",
      });
      const paths = await persistRunPolicyDecision(first, env);
      const firstSnapshotRaw = await fs.readFile(paths.snapshotPath, "utf8");
      const firstSnapshot = JSON.parse(firstSnapshotRaw) as RunPolicyDecisionSnapshot;
      expect(firstSnapshot.runId).toBe("run/alpha");
      expect(firstSnapshot.decision).toBe("allow");

      const second: RunPolicyDecisionSnapshot = {
        ...first,
        decision: "deny",
        reason: "should not overwrite immutable snapshot",
      };
      await persistRunPolicyDecision(second, env);

      const snapshotAfterSecond = JSON.parse(
        await fs.readFile(paths.snapshotPath, "utf8"),
      ) as RunPolicyDecisionSnapshot;
      expect(snapshotAfterSecond.decision).toBe("allow");

      const eventsRaw = await fs.readFile(paths.eventsPath, "utf8");
      const eventLines = eventsRaw
        .split("\n")
        .map((line) => line.trim())
        .filter(Boolean);
      expect(eventLines.length).toBe(2);
      const lastEvent = JSON.parse(eventLines[1] ?? "{}") as RunPolicyDecisionSnapshot;
      expect(lastEvent.decision).toBe("deny");
    } finally {
      await fs.rm(stateDir, { recursive: true, force: true });
    }
  });
});

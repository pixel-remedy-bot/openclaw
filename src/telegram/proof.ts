export type TelegramProofArtifact = {
  screenshotPath: string;
  sha256: string;
  timestampUtc: string;
  sessionKey: string;
  runId: string;
  correlationId: string;
};

const SHA256_RE = /^[a-f0-9]{64}$/i;

function readProofField(obj: Record<string, unknown>, key: keyof TelegramProofArtifact): string {
  const value = obj[key];
  return typeof value === "string" ? value.trim() : "";
}

function isValidUtcTimestamp(value: string): boolean {
  if (!value || !value.endsWith("Z")) {
    return false;
  }
  const parsed = Date.parse(value);
  return Number.isFinite(parsed);
}

export function parseTelegramProofArtifact(value: unknown): TelegramProofArtifact | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) {
    return undefined;
  }
  const obj = value as Record<string, unknown>;
  return {
    screenshotPath: readProofField(obj, "screenshotPath"),
    sha256: readProofField(obj, "sha256"),
    timestampUtc: readProofField(obj, "timestampUtc"),
    sessionKey: readProofField(obj, "sessionKey"),
    runId: readProofField(obj, "runId"),
    correlationId: readProofField(obj, "correlationId"),
  };
}

export function validateTelegramProofArtifact(
  proof: TelegramProofArtifact | undefined,
): string[] {
  if (!proof) {
    return ["proof missing"];
  }
  const issues: string[] = [];
  if (!proof.screenshotPath) {
    issues.push("proof.screenshotPath missing");
  }
  if (!proof.sha256) {
    issues.push("proof.sha256 missing");
  } else if (!SHA256_RE.test(proof.sha256)) {
    issues.push("proof.sha256 invalid");
  }
  if (!proof.timestampUtc) {
    issues.push("proof.timestampUtc missing");
  } else if (!isValidUtcTimestamp(proof.timestampUtc)) {
    issues.push("proof.timestampUtc invalid");
  }
  if (!proof.sessionKey) {
    issues.push("proof.sessionKey missing");
  }
  if (!proof.runId) {
    issues.push("proof.runId missing");
  }
  if (!proof.correlationId) {
    issues.push("proof.correlationId missing");
  }
  return issues;
}

export function formatTelegramProofCaptionBlock(proof: TelegramProofArtifact): string {
  return [
    "[PROOF_ARTIFACT]",
    `screenshotPath=${proof.screenshotPath}`,
    `sha256=${proof.sha256}`,
    `timestampUtc=${proof.timestampUtc}`,
    `sessionKey=${proof.sessionKey}`,
    `runId=${proof.runId}`,
    `correlationId=${proof.correlationId}`,
    "[/PROOF_ARTIFACT]",
  ].join("\n");
}

export function appendTelegramProofCaption(
  text: string | undefined,
  proof: TelegramProofArtifact | undefined,
): string {
  const base = (text ?? "").trim();
  if (!proof) {
    return base;
  }
  const proofBlock = formatTelegramProofCaptionBlock(proof);
  if (!base) {
    return proofBlock;
  }
  if (base.includes("[PROOF_ARTIFACT]")) {
    return base;
  }
  return `${base}\n\n${proofBlock}`;
}

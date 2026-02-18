import path from "node:path";
import { describe, expect, it } from "vitest";
import { splitMediaFromOutput } from "./parse.js";
import { resolveConfigDir } from "../utils.js";

describe("splitMediaFromOutput", () => {
  it("detects audio_as_voice tag and strips it", () => {
    const result = splitMediaFromOutput("Hello [[audio_as_voice]] world");
    expect(result.audioAsVoice).toBe(true);
    expect(result.text).toBe("Hello world");
  });

  it("rejects absolute media paths to prevent LFI", () => {
    const result = splitMediaFromOutput("MEDIA:/Users/pete/My File.png");
    expect(result.mediaUrls).toBeUndefined();
    expect(result.text).toBe("MEDIA:/Users/pete/My File.png");
  });

  it("rejects quoted absolute media paths to prevent LFI", () => {
    const result = splitMediaFromOutput('MEDIA:"/Users/pete/My File.png"');
    expect(result.mediaUrls).toBeUndefined();
    expect(result.text).toBe('MEDIA:"/Users/pete/My File.png"');
  });

  it("accepts local media under default OpenClaw media root", () => {
    const mediaRoot = path.join(resolveConfigDir(), "media");
    const result = splitMediaFromOutput(`MEDIA:${mediaRoot}/checkpoint.png`);
    expect(result.mediaUrls).toEqual([`${mediaRoot}/checkpoint.png`]);
    expect(result.text).toBe("");
  });

  it("accepts local media under custom allowed root from env", () => {
    const prev = process.env.OPENCLAW_MEDIA_ALLOWED_ROOTS;
    process.env.OPENCLAW_MEDIA_ALLOWED_ROOTS = "/Users/pete/Pictures";
    try {
      const result = splitMediaFromOutput("MEDIA:/Users/pete/Pictures/checkpoint.png");
      expect(result.mediaUrls).toEqual(["/Users/pete/Pictures/checkpoint.png"]);
      expect(result.text).toBe("");
    } finally {
      if (prev === undefined) {
        delete process.env.OPENCLAW_MEDIA_ALLOWED_ROOTS;
      } else {
        process.env.OPENCLAW_MEDIA_ALLOWED_ROOTS = prev;
      }
    }
  });

  it("rejects directory traversal media paths to prevent LFI", () => {
    const result = splitMediaFromOutput("MEDIA:../../etc/passwd");
    expect(result.mediaUrls).toBeUndefined();
    expect(result.text).toBe("MEDIA:../../etc/passwd");
  });

  it("captures safe relative media paths", () => {
    const result = splitMediaFromOutput("MEDIA:./screenshots/image.png");
    expect(result.mediaUrls).toEqual(["./screenshots/image.png"]);
    expect(result.text).toBe("");
  });

  it("keeps audio_as_voice detection stable across calls", () => {
    const input = "Hello [[audio_as_voice]]";
    const first = splitMediaFromOutput(input);
    const second = splitMediaFromOutput(input);
    expect(first.audioAsVoice).toBe(true);
    expect(second.audioAsVoice).toBe(true);
  });

  it("keeps MEDIA mentions in prose", () => {
    const input = "The MEDIA: tag fails to deliver";
    const result = splitMediaFromOutput(input);
    expect(result.mediaUrls).toBeUndefined();
    expect(result.text).toBe(input);
  });

  it("parses MEDIA tags with leading whitespace", () => {
    const result = splitMediaFromOutput("  MEDIA:./screenshot.png");
    expect(result.mediaUrls).toEqual(["./screenshot.png"]);
    expect(result.text).toBe("");
  });
});

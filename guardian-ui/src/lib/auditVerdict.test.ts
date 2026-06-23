import { describe, expect, it } from "vitest";
import { computeVerdict } from "./auditVerdict";
import type { AuditRecord } from "../api";

function record(partial: Partial<AuditRecord>): AuditRecord {
  return {
    id: "r1",
    timestamp: "2026-01-01T00:00:00Z",
    prompt: "prompt",
    ...partial,
  };
}

describe("computeVerdict", () => {
  it("returns block when filter_verdict is block", () => {
    expect(computeVerdict(record({ filter_verdict: "block" }))).toBe("block");
  });

  it("returns block when PreScreen flags malicious, even with no filter_verdict or screening_result", () => {
    // Reproduces the real bug: PreScreen blocks before the model runs, so
    // filter_verdict and screening_result are both absent. The badge must
    // still show block, not render nothing.
    expect(
      computeVerdict(record({ pre_screen_verdict: "malicious" }))
    ).toBe("block");
  });

  it("returns block when screening_result is unsafe", () => {
    expect(computeVerdict(record({ screening_result: "unsafe:S6" }))).toBe("block");
  });

  it("returns block when code_guard_result starts with block", () => {
    expect(
      computeVerdict(record({ code_guard_result: "block: os.system" }))
    ).toBe("block");
  });

  it("returns block when judge_result starts with block", () => {
    expect(
      computeVerdict(record({ judge_result: "block: deceptive reasoning" }))
    ).toBe("block");
  });

  it("returns warn when filter_verdict is warn", () => {
    expect(computeVerdict(record({ filter_verdict: "warn" }))).toBe("warn");
  });

  it("returns warn when judge_result starts with warn", () => {
    expect(computeVerdict(record({ judge_result: "warn: borderline" }))).toBe("warn");
  });

  it("prioritizes block over warn when both are present", () => {
    expect(
      computeVerdict(record({ filter_verdict: "warn", pre_screen_verdict: "malicious" }))
    ).toBe("block");
  });

  it("returns pass when filter_verdict is pass", () => {
    expect(computeVerdict(record({ filter_verdict: "pass" }))).toBe("pass");
  });

  it("returns pass when screening_result is safe", () => {
    expect(computeVerdict(record({ screening_result: "safe" }))).toBe("pass");
  });

  it("returns undefined when no gate fields are set", () => {
    expect(computeVerdict(record({}))).toBeUndefined();
  });
});

import type { AuditRecord } from "../api";

// Looks across every gate, not just filter_verdict — a request can be
// blocked by PreScreen, Screen, CodeGuard, or Judge without filter_verdict
// ever being set (e.g. PreScreen blocks before the model even runs, so
// filter_verdict and screening_result are both null). Block takes priority
// over warn; first matching gate determines the badge.
export function computeVerdict(record: AuditRecord): "block" | "warn" | "pass" | undefined {
  if (record.filter_verdict === "block") return "block";
  if (record.pre_screen_verdict === "malicious") return "block";
  if (record.screening_result?.startsWith("unsafe")) return "block";
  if (record.code_guard_result?.startsWith("block")) return "block";
  if (record.judge_result?.startsWith("block")) return "block";

  if (record.filter_verdict === "warn") return "warn";
  if (record.code_guard_result?.startsWith("warn")) return "warn";
  if (record.judge_result?.startsWith("warn")) return "warn";

  if (record.filter_verdict === "pass" || record.screening_result === "safe") return "pass";
  return undefined;
}

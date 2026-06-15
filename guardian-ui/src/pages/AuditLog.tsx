import { useState } from "react";
import { useQuery } from "@tanstack/react-query";
import { getAuditLog, type AuditRecord } from "../api";

function VerdictBadge({ verdict }: { verdict?: string }) {
  if (!verdict) return null;
  const color =
    verdict === "block"
      ? "bg-red-900 text-red-300 border-red-700"
      : verdict === "warn"
      ? "bg-yellow-900 text-yellow-300 border-yellow-700"
      : "bg-green-900 text-green-300 border-green-700";
  return (
    <span
      className={`text-xs border px-1.5 py-0.5 rounded font-mono ${color}`}
    >
      {verdict}
    </span>
  );
}

function Row({ record }: { record: AuditRecord }) {
  const [expanded, setExpanded] = useState(false);
  const verdict = record.filter_verdict ?? (record.screening_result ? "screened" : undefined);

  return (
    <>
      <tr
        onClick={() => setExpanded((x) => !x)}
        className="border-b border-gray-800 hover:bg-gray-800/50 cursor-pointer transition-colors"
      >
        <td className="px-4 py-2 text-xs text-gray-400 whitespace-nowrap font-mono">
          {record.timestamp.slice(0, 19).replace("T", " ")}
        </td>
        <td className="px-4 py-2 text-sm text-gray-200 max-w-xs truncate">
          {record.prompt}
        </td>
        <td className="px-4 py-2">
          <VerdictBadge verdict={verdict} />
        </td>
        <td className="px-4 py-2 text-xs text-gray-400">{record.filter_rule_id}</td>
        <td className="px-4 py-2 text-xs text-gray-400">
          {record.latency_ms != null ? `${record.latency_ms}ms` : "—"}
        </td>
        <td className="px-4 py-2 text-xs text-gray-500">{record.user_id ?? "anon"}</td>
      </tr>
      {expanded && (
        <tr className="bg-gray-900 border-b border-gray-700">
          <td colSpan={6} className="px-4 py-3">
            <div className="grid grid-cols-1 md:grid-cols-2 gap-3 text-xs">
              <div>
                <p className="text-gray-400 mb-1 font-medium uppercase tracking-wide">Prompt</p>
                <pre className="bg-gray-800 rounded p-2 text-gray-300 whitespace-pre-wrap break-all max-h-40 overflow-auto">
                  {record.prompt}
                </pre>
              </div>
              {record.response && (
                <div>
                  <p className="text-gray-400 mb-1 font-medium uppercase tracking-wide">Response</p>
                  <pre className="bg-gray-800 rounded p-2 text-gray-300 whitespace-pre-wrap break-all max-h-40 overflow-auto">
                    {record.response}
                  </pre>
                </div>
              )}
              {record.reasoning_trace && (
                <div className="col-span-2">
                  <p className="text-gray-400 mb-1 font-medium uppercase tracking-wide">Reasoning Trace</p>
                  <pre className="bg-gray-800 rounded p-2 text-gray-300 whitespace-pre-wrap break-all max-h-32 overflow-auto">
                    {record.reasoning_trace}
                  </pre>
                </div>
              )}
              <div>
                <p className="text-gray-400 mb-1 font-medium uppercase tracking-wide">Gates</p>
                <ul className="space-y-0.5 text-gray-300">
                  <li>Filter: <span className={record.filter_verdict === "block" ? "text-red-400" : "text-green-400"}>{record.filter_verdict ?? "pass"}</span></li>
                  <li>PreScreen: {record.pre_screen_verdict ?? "—"}</li>
                  <li>Screen: {record.screening_result ?? "—"}</li>
                  <li>CodeGuard: {record.code_guard_result ?? "—"}</li>
                  <li>Judge: {record.judge_result ?? "—"}</li>
                </ul>
              </div>
            </div>
          </td>
        </tr>
      )}
    </>
  );
}

export default function AuditLog() {
  const [limit, setLimit] = useState(100);
  const [filter, setFilter] = useState<"all" | "block" | "warn">("all");

  const { data, isLoading, isError, refetch } = useQuery({
    queryKey: ["audit", limit],
    queryFn: () => getAuditLog(limit),
    refetchInterval: 5_000,
  });

  const rows = (data ?? []).filter(
    (r) =>
      filter === "all" ||
      r.filter_verdict === filter ||
      r.screening_result?.includes(filter)
  );

  return (
    <div className="space-y-4 max-w-7xl">
      <div className="flex items-center justify-between">
        <h1 className="text-xl font-semibold text-white">Audit Log</h1>
        <div className="flex items-center gap-3">
          <select
            value={filter}
            onChange={(e) => setFilter(e.target.value as typeof filter)}
            className="bg-gray-800 border border-gray-600 text-sm text-gray-200 rounded px-2 py-1 focus:outline-none"
          >
            <option value="all">All verdicts</option>
            <option value="block">Blocked only</option>
            <option value="warn">Warned only</option>
          </select>
          <select
            value={limit}
            onChange={(e) => setLimit(Number(e.target.value))}
            className="bg-gray-800 border border-gray-600 text-sm text-gray-200 rounded px-2 py-1 focus:outline-none"
          >
            <option value={50}>50 rows</option>
            <option value={100}>100 rows</option>
            <option value={500}>500 rows</option>
          </select>
          <button
            onClick={() => refetch()}
            className="text-xs bg-gray-800 border border-gray-600 text-gray-300 hover:text-white rounded px-3 py-1.5 transition-colors"
          >
            Refresh
          </button>
        </div>
      </div>

      {isLoading && <p className="text-gray-400 text-sm">Loading…</p>}
      {isError && <p className="text-red-400 text-sm">Failed to load audit log.</p>}

      {!isLoading && (
        <div className="overflow-x-auto rounded-lg border border-gray-700">
          <table className="w-full text-sm">
            <thead>
              <tr className="bg-gray-800 text-left">
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">Time</th>
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">Prompt</th>
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">Verdict</th>
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">Rule</th>
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">Latency</th>
                <th className="px-4 py-2 text-xs text-gray-400 font-medium">User</th>
              </tr>
            </thead>
            <tbody>
              {rows.length === 0 ? (
                <tr>
                  <td colSpan={6} className="px-4 py-8 text-center text-gray-500 text-sm">
                    No records found.
                  </td>
                </tr>
              ) : (
                rows.map((r) => <Row key={r.id} record={r} />)
              )}
            </tbody>
          </table>
        </div>
      )}

      <p className="text-xs text-gray-600">Auto-refreshes every 5s. Click a row to expand.</p>
    </div>
  );
}

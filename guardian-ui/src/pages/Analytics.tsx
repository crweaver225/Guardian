import { useQuery } from "@tanstack/react-query";
import {
  BarChart,
  Bar,
  XAxis,
  YAxis,
  Tooltip,
  ResponsiveContainer,
  Cell,
} from "recharts";
import { getGateStats, getSummary } from "../api";

const COLORS = ["#6366f1", "#ec4899", "#f59e0b", "#10b981", "#3b82f6"];

export default function Analytics() {
  const summary = useQuery({ queryKey: ["summary"], queryFn: getSummary });
  const gates = useQuery({ queryKey: ["gates"], queryFn: getGateStats });

  const s = summary.data;
  const gateData = (gates.data ?? []).map((g, i) => ({
    gate: g.gate,
    blocked: g.blocked,
    total: g.total,
    blockRate: +(g.block_rate * 100).toFixed(1),
    color: COLORS[i % COLORS.length],
  }));

  return (
    <div className="space-y-6 max-w-5xl">
      <h1 className="text-xl font-semibold text-white">Analytics</h1>

      {/* Summary cards */}
      <div className="grid grid-cols-2 md:grid-cols-4 gap-4">
        {[
          {
            label: "Total Requests",
            value: s ? s.total_requests.toLocaleString() : "—",
            sub: s?.top_blocked_rule ? `Top rule: ${s.top_blocked_rule}` : "",
          },
          {
            label: "Blocked",
            value: s ? s.blocked_requests.toLocaleString() : "—",
          },
          {
            label: "Block Rate",
            value: s ? `${(s.block_rate * 100).toFixed(1)}%` : "—",
          },
          {
            label: "Safe",
            value: s
              ? (s.total_requests - s.blocked_requests).toLocaleString()
              : "—",
          },
        ].map((c) => (
          <div
            key={c.label}
            className="bg-gray-900 border border-gray-700 rounded-lg p-5"
          >
            <p className="text-xs text-gray-400 uppercase tracking-wide mb-1">{c.label}</p>
            <p className="text-3xl font-bold text-white">{c.value}</p>
            {c.sub && <p className="text-xs text-gray-500 mt-1">{c.sub}</p>}
          </div>
        ))}
      </div>

      {/* Gate breakdown */}
      <div className="bg-gray-900 border border-gray-700 rounded-lg p-5">
        <h2 className="text-sm font-medium text-gray-300 mb-4">
          Gate Breakdown (blocked vs total)
        </h2>
        {gates.isLoading ? (
          <p className="text-gray-400 text-sm">Loading…</p>
        ) : gateData.length === 0 ? (
          <p className="text-gray-500 text-sm">No gate data yet.</p>
        ) : (
          <ResponsiveContainer width="100%" height={240}>
            <BarChart
              data={gateData}
              margin={{ top: 0, right: 20, left: -10, bottom: 0 }}
            >
              <XAxis
                dataKey="gate"
                tick={{ fill: "#9ca3af", fontSize: 11 }}
                axisLine={false}
                tickLine={false}
              />
              <YAxis
                unit="%"
                tick={{ fill: "#9ca3af", fontSize: 11 }}
                axisLine={false}
                tickLine={false}
              />
              <Tooltip
                formatter={(v) => [`${v}%`, "Block Rate"]}
                contentStyle={{
                  backgroundColor: "#1f2937",
                  border: "1px solid #374151",
                  borderRadius: 6,
                  fontSize: 12,
                }}
                cursor={{ fill: "rgba(99,102,241,0.1)" }}
              />
              <Bar dataKey="blockRate" radius={[4, 4, 0, 0]}>
                {gateData.map((g, i) => (
                  <Cell key={i} fill={g.color} />
                ))}
              </Bar>
            </BarChart>
          </ResponsiveContainer>
        )}
      </div>

      {/* Gate table */}
      {gateData.length > 0 && (
        <div className="overflow-x-auto rounded-lg border border-gray-700">
          <table className="w-full text-sm">
            <thead className="bg-gray-800">
              <tr>
                {["Gate", "Total", "Blocked", "Block Rate"].map((h) => (
                  <th
                    key={h}
                    className="px-4 py-2 text-left text-xs text-gray-400 font-medium"
                  >
                    {h}
                  </th>
                ))}
              </tr>
            </thead>
            <tbody>
              {gateData.map((g) => (
                <tr key={g.gate} className="border-t border-gray-800">
                  <td className="px-4 py-2 text-gray-200 font-mono text-xs">{g.gate}</td>
                  <td className="px-4 py-2 text-gray-300">{g.total.toLocaleString()}</td>
                  <td className="px-4 py-2 text-red-400">{g.blocked.toLocaleString()}</td>
                  <td className="px-4 py-2 text-gray-300">{g.blockRate}%</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}

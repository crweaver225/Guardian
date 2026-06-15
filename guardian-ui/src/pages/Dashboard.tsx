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

function StatCard({
  label,
  value,
  sub,
}: {
  label: string;
  value: string | number;
  sub?: string;
}) {
  return (
    <div className="bg-gray-900 border border-gray-700 rounded-lg p-5">
      <p className="text-xs text-gray-400 uppercase tracking-wide mb-1">{label}</p>
      <p className="text-3xl font-bold text-white">{value}</p>
      {sub && <p className="text-xs text-gray-500 mt-1">{sub}</p>}
    </div>
  );
}

const COLORS = ["#6366f1", "#ec4899", "#f59e0b", "#10b981"];

export default function Dashboard() {
  const summary = useQuery({ queryKey: ["summary"], queryFn: getSummary });
  const gates = useQuery({ queryKey: ["gates"], queryFn: getGateStats });

  if (summary.isLoading) return <p className="text-gray-400">Loading…</p>;
  if (summary.isError)
    return <p className="text-red-400">Failed to load analytics.</p>;

  const s = summary.data!;
  const gateData = (gates.data ?? []).map((g) => ({
    gate: g.gate,
    "Block Rate %": +(g.block_rate * 100).toFixed(1),
    blocked: g.blocked,
    total: g.total,
  }));

  return (
    <div className="space-y-6 max-w-5xl">
      <h1 className="text-xl font-semibold text-white">Dashboard</h1>

      <div className="grid grid-cols-2 md:grid-cols-4 gap-4">
        <StatCard
          label="Total Requests"
          value={s.total_requests.toLocaleString()}
          sub={s.top_blocked_rule ? `Top rule: ${s.top_blocked_rule}` : undefined}
        />
        <StatCard
          label="Blocked"
          value={s.blocked_requests.toLocaleString()}
        />
        <StatCard
          label="Block Rate"
          value={`${(s.block_rate * 100).toFixed(1)}%`}
        />
        <StatCard
          label="Safe Requests"
          value={(s.total_requests - s.blocked_requests).toLocaleString()}
        />
      </div>

      {gateData.length > 0 && (
        <div className="bg-gray-900 border border-gray-700 rounded-lg p-5">
          <h2 className="text-sm font-medium text-gray-300 mb-4">
            Gate Block Rates
          </h2>
          <ResponsiveContainer width="100%" height={220}>
            <BarChart data={gateData} margin={{ top: 0, right: 20, left: -10, bottom: 0 }}>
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
                contentStyle={{
                  backgroundColor: "#1f2937",
                  border: "1px solid #374151",
                  borderRadius: 6,
                  fontSize: 12,
                }}
                cursor={{ fill: "rgba(99,102,241,0.1)" }}
              />
              <Bar dataKey="Block Rate %" radius={[4, 4, 0, 0]}>
                {gateData.map((_, i) => (
                  <Cell key={i} fill={COLORS[i % COLORS.length]} />
                ))}
              </Bar>
            </BarChart>
          </ResponsiveContainer>
        </div>
      )}
    </div>
  );
}

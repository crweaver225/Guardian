import { useState } from "react";
import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import { getConfig, patchConfig, getConfigHistory, getModels, activateModel } from "../api";

const INFERENCE_URL =
  import.meta.env.VITE_INFERENCE_URL ?? "http://localhost:8001";

const GATE_KEYS = [
  { key: "screener.mode", label: "LLaMA Guard (screener)", enableKey: "screener.enabled" },
  {
    key: "pre_screener.mode",
    label: "PromptGuard (pre-screener)",
    enableKey: "pre_screener.enabled",
  },
  { key: "code_guard.mode", label: "CodeGuard", enableKey: "code_guard.enabled" },
  {
    key: "reasoning_judge.mode",
    label: "Reasoning Judge",
    enableKey: "reasoning_judge.enabled",
  },
  { key: "agent_judge.mode", label: "Agent Judge", enableKey: "agent_judge.enabled" },
];

function GateRow({
  gateKey,
  enableKey,
  label,
  config,
  onChange,
}: {
  gateKey: string;
  enableKey: string;
  label: string;
  config: Record<string, string>;
  onChange: (patch: Record<string, string>) => void;
}) {
  const enabled = config[enableKey] !== "false";
  const mode = config[gateKey] ?? "hard_block";

  return (
    <tr className="border-t border-gray-800">
      <td className="px-4 py-3 text-sm text-gray-200">{label}</td>
      <td className="px-4 py-3">
        <button
          onClick={() => onChange({ [enableKey]: enabled ? "false" : "true" })}
          className={`relative inline-flex h-5 w-9 items-center rounded-full transition-colors ${
            enabled ? "bg-indigo-600" : "bg-gray-600"
          }`}
        >
          <span
            className={`inline-block h-3.5 w-3.5 transform rounded-full bg-white transition-transform ${
              enabled ? "translate-x-4" : "translate-x-1"
            }`}
          />
        </button>
      </td>
      <td className="px-4 py-3">
        <select
          value={mode}
          onChange={(e) => onChange({ [gateKey]: e.target.value })}
          disabled={!enabled}
          className="bg-gray-800 border border-gray-600 text-xs text-gray-200 rounded px-2 py-1 disabled:opacity-40 focus:outline-none"
        >
          <option value="hard_block">hard_block</option>
          <option value="warn_only">warn_only</option>
        </select>
      </td>
    </tr>
  );
}

export default function Config() {
  const qc = useQueryClient();
  const [toast, setToast] = useState<string | null>(null);

  const { data: config = {}, isLoading: cfgLoading } = useQuery({
    queryKey: ["config"],
    queryFn: getConfig,
  });

  const { data: history = [] } = useQuery({
    queryKey: ["config-history"],
    queryFn: () => getConfigHistory(20),
  });

  const { data: models = [], refetch: refetchModels } = useQuery({
    queryKey: ["models"],
    queryFn: () => getModels(INFERENCE_URL),
  });

  const patchMut = useMutation({
    mutationFn: patchConfig,
    onSuccess: (result) => {
      qc.invalidateQueries({ queryKey: ["config"] });
      qc.invalidateQueries({ queryKey: ["config-history"] });
      setToast(`Applied: ${result.applied?.join(", ") || "no changes"}`);
      setTimeout(() => setToast(null), 3000);
    },
  });

  const activateMut = useMutation({
    mutationFn: (path: string) => activateModel(INFERENCE_URL, path),
    onSuccess: () => {
      refetchModels();
      setToast("Model activated.");
      setTimeout(() => setToast(null), 3000);
    },
  });

  function applyGateChange(patch: Record<string, string>) {
    patchMut.mutate(patch);
  }

  const [sysPrompt, setSysPrompt] = useState<string | null>(null);
  const effectiveSysPrompt = sysPrompt ?? config["default_system_prompt"] ?? "";

  if (cfgLoading) return <p className="text-gray-400">Loading…</p>;

  return (
    <div className="space-y-6 max-w-4xl">
      <h1 className="text-xl font-semibold text-white">Configuration</h1>

      {toast && (
        <div className="bg-indigo-900/40 border border-indigo-700 rounded p-2 text-sm text-indigo-300">
          {toast}
        </div>
      )}

      {/* Gate toggles */}
      <div className="bg-gray-900 border border-gray-700 rounded-lg overflow-hidden">
        <div className="px-4 py-3 border-b border-gray-700">
          <h2 className="text-sm font-medium text-gray-300">Safety Gates</h2>
          <p className="text-xs text-gray-500 mt-0.5">
            Changes take effect immediately — no restart required.
          </p>
        </div>
        <table className="w-full text-sm">
          <thead className="bg-gray-800">
            <tr>
              <th className="px-4 py-2 text-left text-xs text-gray-400 font-medium">Gate</th>
              <th className="px-4 py-2 text-left text-xs text-gray-400 font-medium">Enabled</th>
              <th className="px-4 py-2 text-left text-xs text-gray-400 font-medium">Mode</th>
            </tr>
          </thead>
          <tbody>
            {GATE_KEYS.map((g) => (
              <GateRow
                key={g.key}
                gateKey={g.key}
                enableKey={g.enableKey}
                label={g.label}
                config={config}
                onChange={applyGateChange}
              />
            ))}
          </tbody>
        </table>
      </div>

      {/* Default system prompt */}
      <div className="bg-gray-900 border border-gray-700 rounded-lg p-4 space-y-3">
        <h2 className="text-sm font-medium text-gray-300">Default System Prompt</h2>
        <textarea
          rows={3}
          value={effectiveSysPrompt}
          onChange={(e) => setSysPrompt(e.target.value)}
          placeholder="Prepended to every /chat request as a system message…"
          className="w-full bg-gray-800 border border-gray-600 rounded px-3 py-2 text-sm text-white placeholder-gray-500 focus:outline-none focus:border-indigo-500 resize-none"
        />
        <button
          onClick={() =>
            patchMut.mutate({ default_system_prompt: effectiveSysPrompt })
          }
          disabled={patchMut.isPending}
          className="bg-indigo-600 hover:bg-indigo-500 disabled:opacity-40 text-white text-xs px-3 py-1.5 rounded transition-colors"
        >
          Save
        </button>
      </div>

      {/* Model registry */}
      <div className="bg-gray-900 border border-gray-700 rounded-lg overflow-hidden">
        <div className="px-4 py-3 border-b border-gray-700 flex items-center justify-between">
          <h2 className="text-sm font-medium text-gray-300">Model Registry</h2>
          <button
            onClick={() => refetchModels()}
            className="text-xs text-gray-400 hover:text-gray-200 transition-colors"
          >
            Refresh
          </button>
        </div>
        {models.length === 0 ? (
          <p className="px-4 py-6 text-sm text-gray-500 text-center">
            No .gguf files found in models/
          </p>
        ) : (
          <table className="w-full text-sm">
            <thead className="bg-gray-800">
              <tr>
                {["Model", "Size", "Status", ""].map((h) => (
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
              {models.map((m) => (
                <tr key={m.path} className="border-t border-gray-800">
                  <td className="px-4 py-2 text-gray-200 font-mono text-xs">{m.name}</td>
                  <td className="px-4 py-2 text-gray-400 text-xs">{m.size_mb} MB</td>
                  <td className="px-4 py-2">
                    {m.is_active ? (
                      <span className="text-xs text-green-400 border border-green-700 bg-green-900/20 px-2 py-0.5 rounded">
                        active
                      </span>
                    ) : (
                      <span className="text-xs text-gray-500">inactive</span>
                    )}
                  </td>
                  <td className="px-4 py-2">
                    {!m.is_active && (
                      <button
                        onClick={() => activateMut.mutate(m.path)}
                        disabled={activateMut.isPending}
                        className="text-xs text-indigo-400 hover:text-indigo-300 disabled:opacity-40 transition-colors"
                      >
                        {activateMut.isPending ? "Activating…" : "Activate"}
                      </button>
                    )}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        )}
      </div>

      {/* Config history */}
      {history.length > 0 && (
        <div className="bg-gray-900 border border-gray-700 rounded-lg p-4">
          <h2 className="text-sm font-medium text-gray-300 mb-3">Config Change History</h2>
          <div className="overflow-x-auto">
            <table className="w-full text-xs">
              <thead>
                <tr className="border-b border-gray-700">
                  {["Time", "Key", "Old", "New", "By"].map((h) => (
                    <th key={h} className="px-3 py-1.5 text-left text-gray-400 font-medium">
                      {h}
                    </th>
                  ))}
                </tr>
              </thead>
              <tbody>
                {history.map((e) => (
                  <tr key={e.id} className="border-t border-gray-800">
                    <td className="px-3 py-1.5 text-gray-400 font-mono">
                      {e.changed_at.slice(0, 19).replace("T", " ")}
                    </td>
                    <td className="px-3 py-1.5 text-indigo-300 font-mono">{e.key}</td>
                    <td className="px-3 py-1.5 text-gray-500">{e.old_value ?? "—"}</td>
                    <td className="px-3 py-1.5 text-gray-200">{e.new_value}</td>
                    <td className="px-3 py-1.5 text-gray-400">{e.changed_by}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </div>
      )}
    </div>
  );
}

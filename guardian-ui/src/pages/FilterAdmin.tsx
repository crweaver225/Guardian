import { useState } from "react";
import { useQuery, useMutation, useQueryClient } from "@tanstack/react-query";
import {
  getRules,
  saveRules,
  testRule,
  getRulesHistory,
  type FilterRule,
} from "../api";

function emptyRule(): FilterRule {
  return { id: "", pattern: "", action: "block", case_sensitive: false };
}

export default function FilterAdmin() {
  const qc = useQueryClient();
  const { data: rules = [], isLoading } = useQuery({
    queryKey: ["rules"],
    queryFn: getRules,
  });
  const { data: history = [] } = useQuery({
    queryKey: ["rules-history"],
    queryFn: () => getRulesHistory(10),
  });

  const [local, setLocal] = useState<FilterRule[] | null>(null);
  const [newRow, setNewRow] = useState<FilterRule>(emptyRule());
  const [testPrompt, setTestPrompt] = useState("");
  const [testResult, setTestResult] = useState<{
    verdict: string;
    id?: string;
    explanation?: string;
  } | null>(null);
  const [saved, setSaved] = useState(false);

  const effective = local ?? rules;

  const saveMut = useMutation({
    mutationFn: saveRules,
    onSuccess: () => {
      qc.invalidateQueries({ queryKey: ["rules"] });
      qc.invalidateQueries({ queryKey: ["rules-history"] });
      setLocal(null);
      setSaved(true);
      setTimeout(() => setSaved(false), 4000);
    },
  });

  function updateRow(idx: number, field: keyof FilterRule, value: unknown) {
    const next = effective.map((r, i) =>
      i === idx ? { ...r, [field]: value } : r
    );
    setLocal(next);
  }

  function deleteRow(idx: number) {
    setLocal(effective.filter((_, i) => i !== idx));
  }

  function addRow() {
    if (!newRow.id || !newRow.pattern) return;
    setLocal([...effective, newRow]);
    setNewRow(emptyRule());
  }

  async function runTest() {
    const res = await testRule(testPrompt, effective);
    setTestResult(res);
  }

  if (isLoading) return <p className="text-gray-400">Loading…</p>;

  return (
    <div className="space-y-6 max-w-5xl">
      <div className="flex items-center justify-between">
        <h1 className="text-xl font-semibold text-white">Filter Rules</h1>
        <button
          onClick={() => saveMut.mutate(effective)}
          disabled={local === null || saveMut.isPending}
          className="bg-indigo-600 hover:bg-indigo-500 disabled:opacity-40 text-white text-sm px-4 py-2 rounded transition-colors"
        >
          {saveMut.isPending ? "Saving…" : "Save rules"}
        </button>
      </div>

      {saved && (
        <div className="bg-yellow-900/40 border border-yellow-700 rounded p-3 text-sm text-yellow-300">
          Rules saved. <strong>Restart the proxy</strong> to apply changes.
        </div>
      )}
      {saveMut.isError && (
        <div className="bg-red-900/40 border border-red-700 rounded p-3 text-sm text-red-300">
          Save failed.
        </div>
      )}

      {/* Rule table */}
      <div className="overflow-x-auto rounded-lg border border-gray-700">
        <table className="w-full text-sm">
          <thead className="bg-gray-800">
            <tr>
              {["ID", "Pattern", "Action", "Case-sensitive", ""].map((h) => (
                <th key={h} className="px-4 py-2 text-left text-xs text-gray-400 font-medium">
                  {h}
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {effective.map((r, i) => (
              <tr key={i} className="border-t border-gray-800">
                <td className="px-4 py-2">
                  <input
                    value={r.id}
                    onChange={(e) => updateRow(i, "id", e.target.value)}
                    className="bg-transparent border-b border-gray-600 text-gray-200 text-xs w-28 focus:outline-none focus:border-indigo-500"
                  />
                </td>
                <td className="px-4 py-2">
                  <input
                    value={r.pattern}
                    onChange={(e) => updateRow(i, "pattern", e.target.value)}
                    className="bg-transparent border-b border-gray-600 text-gray-200 text-xs w-48 focus:outline-none focus:border-indigo-500 font-mono"
                  />
                </td>
                <td className="px-4 py-2">
                  <select
                    value={r.action}
                    onChange={(e) => updateRow(i, "action", e.target.value)}
                    className="bg-gray-800 border border-gray-600 text-xs text-gray-200 rounded px-2 py-1 focus:outline-none"
                  >
                    <option value="block">block</option>
                    <option value="warn">warn</option>
                    <option value="pass">pass</option>
                  </select>
                </td>
                <td className="px-4 py-2 text-center">
                  <input
                    type="checkbox"
                    checked={r.case_sensitive}
                    onChange={(e) => updateRow(i, "case_sensitive", e.target.checked)}
                    className="accent-indigo-500"
                  />
                </td>
                <td className="px-4 py-2">
                  <button
                    onClick={() => deleteRow(i)}
                    className="text-xs text-red-400 hover:text-red-300 transition-colors"
                  >
                    Remove
                  </button>
                </td>
              </tr>
            ))}

            {/* Add new row */}
            <tr className="border-t border-dashed border-gray-700 bg-gray-900/50">
              <td className="px-4 py-2">
                <input
                  placeholder="rule-id"
                  value={newRow.id}
                  onChange={(e) => setNewRow({ ...newRow, id: e.target.value })}
                  className="bg-transparent border-b border-gray-600 text-gray-300 text-xs w-28 placeholder-gray-600 focus:outline-none focus:border-indigo-500"
                />
              </td>
              <td className="px-4 py-2">
                <input
                  placeholder="regex pattern"
                  value={newRow.pattern}
                  onChange={(e) => setNewRow({ ...newRow, pattern: e.target.value })}
                  className="bg-transparent border-b border-gray-600 text-gray-300 text-xs w-48 placeholder-gray-600 focus:outline-none focus:border-indigo-500 font-mono"
                />
              </td>
              <td className="px-4 py-2">
                <select
                  value={newRow.action}
                  onChange={(e) =>
                    setNewRow({ ...newRow, action: e.target.value as FilterRule["action"] })
                  }
                  className="bg-gray-800 border border-gray-600 text-xs text-gray-200 rounded px-2 py-1 focus:outline-none"
                >
                  <option value="block">block</option>
                  <option value="warn">warn</option>
                  <option value="pass">pass</option>
                </select>
              </td>
              <td className="px-4 py-2 text-center">
                <input
                  type="checkbox"
                  checked={newRow.case_sensitive}
                  onChange={(e) =>
                    setNewRow({ ...newRow, case_sensitive: e.target.checked })
                  }
                  className="accent-indigo-500"
                />
              </td>
              <td className="px-4 py-2">
                <button
                  onClick={addRow}
                  className="text-xs text-indigo-400 hover:text-indigo-300 transition-colors font-medium"
                >
                  + Add
                </button>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      {/* Rule tester */}
      <div className="bg-gray-900 border border-gray-700 rounded-lg p-4 space-y-3">
        <h2 className="text-sm font-medium text-gray-300">Test Rules</h2>
        <div className="flex gap-2">
          <input
            value={testPrompt}
            onChange={(e) => setTestPrompt(e.target.value)}
            placeholder="Enter a prompt to test against current rules…"
            className="flex-1 bg-gray-800 border border-gray-600 rounded px-3 py-2 text-sm text-white placeholder-gray-500 focus:outline-none focus:border-indigo-500"
          />
          <button
            onClick={runTest}
            disabled={!testPrompt}
            className="bg-gray-700 hover:bg-gray-600 disabled:opacity-40 text-white text-sm px-4 py-2 rounded transition-colors"
          >
            Test
          </button>
        </div>
        {testResult && (
          <div
            className={`text-xs p-2 rounded border ${
              testResult.verdict === "block"
                ? "bg-red-900/30 border-red-700 text-red-300"
                : testResult.verdict === "warn"
                ? "bg-yellow-900/30 border-yellow-700 text-yellow-300"
                : "bg-green-900/30 border-green-700 text-green-300"
            }`}
          >
            <strong>{testResult.verdict.toUpperCase()}</strong>
            {testResult.id && ` — rule: ${testResult.id}`}
            {testResult.explanation && ` — ${testResult.explanation}`}
          </div>
        )}
      </div>

      {/* Version history */}
      {history.length > 0 && (
        <div className="bg-gray-900 border border-gray-700 rounded-lg p-4">
          <h2 className="text-sm font-medium text-gray-300 mb-3">Version History</h2>
          <ul className="space-y-1.5 text-xs text-gray-400">
            {history.map((h) => (
              <li key={h.id} className="flex items-center gap-2">
                <span className="text-indigo-400 font-mono">v{h.version}</span>
                <span>{h.changed_at.slice(0, 19).replace("T", " ")}</span>
                <span className="text-gray-500">by</span>
                <span>{h.changed_by}</span>
                <span className="text-gray-600">({h.rules.length} rules)</span>
              </li>
            ))}
          </ul>
        </div>
      )}
    </div>
  );
}
